-- DEPLOYMENT: ALTER PROCEDURE usp_job_autowave_orders_produce
-- Author: Joshua Ross
-- Date:   2026-06-11
-- Change log:
--   2026-06-11  Joshua Ross  SECOND-RUN MERGE:
--                            On re-run, if an existing produce-domain wave for
--                            the same group is in status 'N' or 'H', append the
--                            new orders to it instead of creating a duplicate.
--                            Group key = channel + ship_to_code, EXCEPT MARKET
--                            which collapses ship_to (mirrors the DENSE_RANK).
--                            Domain guard: wave has a Produce line and no
--                            Meat/Seafoods line.
--                            Includes a per-order RELEASE-RACE GUARD: if a matched
--                            wave stops being N/H between detection and the attach
--                            (e.g. released by usp_job_autorelease_waves_produce,
--                            which uses a different applock), a fresh wave is
--                            created for the remaining orders instead of failing.

CREATE PROCEDURE [dbo].[usp_job_autowave_orders_produce]
     @in_wh_id              NVARCHAR(20)
    ,@in_debug              TINYINT = 0
AS
/*
    Auto-waves orders for the Produce department exclusively.
    Channels handled: P (default), PWH (Produce Wholesale), MARKET, DNP.
    Rest day: Saturday (weekday = 7).  Friday (weekday = 6) looks +2 to Sunday.

    Department exclusion:
      1. EXISTS Produce line on the order.
      2. NOT EXISTS any Meat or Seafoods line (mixed protein goes to Meat proc).

    MARKET channel collapses all ship_to_codes into one wave.

    SECOND-RUN MERGE (2026-06-11):
      Each run group is matched against existing status N/H produce-domain waves
      with the same promised_date + channel (+ ship_to_code, except MARKET which
      ignores ship_to).  Matched groups reuse the existing wave_id; unmatched
      groups create new waves.
*/

DECLARE
    @c_vchObjName               uddt_obj_name,
    @v_nSysErrorNum             INTEGER,
    @v_vchMsg                   uddt_output_msg,
    @c_nErrorLineOffSet         INTEGER

DECLARE
     @wave_id                NVARCHAR(30)
    ,@wave_seed              INT
    ,@wave_num               INT
    ,@promise_date           DATETIME
    ,@order_number           NVARCHAR(30)
    ,@today_str              NVARCHAR(8)
    ,@lock_result            INT
    ,@new_cnt                INT
    ,@new_wave_id            NVARCHAR(30)   -- guard: replacement wave id
    ,@guard_pfx              NVARCHAR(30)   -- guard: wave id prefix (c2 + date + '-')
    ,@guard_channel          NVARCHAR(20)   -- guard: channel of the affected group

SET @c_vchObjName = N'usp_job_autowave_orders_produce';
SET @v_vchMsg  = N'NONE';
SET @v_nSysErrorNum = 0;
SET @c_nErrorLineOffSet = 9;
SET @today_str = REPLACE(CONVERT(NVARCHAR(8),GETDATE(),1),'/','');

DECLARE @orders TABLE (
     id                     INT IDENTITY(1,1)
    ,wh_id                  NVARCHAR(20)
    ,order_number           NVARCHAR(30)
    ,ship_to_code           NVARCHAR(30)
    ,class_dept             NVARCHAR(30)
    ,item_department        NVARCHAR(30)
    ,channel                NVARCHAR(20)
    ,wave_num               INT
    ,PRIMARY KEY (wh_id, order_number)
)

DECLARE @waves TABLE (
     id                     INT IDENTITY(1,1)
    ,wave_num               INT
    ,wave_id                NVARCHAR(30)
    ,[status]               NCHAR
)

DECLARE @groups TABLE (
     wave_num               INT PRIMARY KEY
    ,channel                NVARCHAR(20)
    ,ship_to_code           NVARCHAR(30)
    ,existing_wave_id       NVARCHAR(30) NULL
    ,new_rank               INT NULL
    ,wave_id                NVARCHAR(30) NULL
)

BEGIN TRY

    -- Kill switch
    IF NOT EXISTS (
        SELECT 1
        FROM t_whse_control WITH (NOLOCK)
        WHERE wh_id = @in_wh_id
            AND control_type = 'AUTOWAVE_PROD_ENABLE'
            AND next_value = 1
    )
        GOTO EXIT_LABEL

    -- Schedule: rests Saturday, Friday looks +2 to Sunday
    SELECT @promise_date =
        CASE
            WHEN DATEPART(weekday, GETDATE()) = 7 THEN NULL
            WHEN DATEPART(weekday, GETDATE()) = 6 THEN CONVERT(NVARCHAR(10), GETDATE()+2, 101)
            ELSE                                       CONVERT(NVARCHAR(10), GETDATE()+1, 101)
        END

    IF @promise_date IS NULL
        GOTO EXIT_LABEL

    -- Pull orders with >=1 Produce line and no Meat/Seafoods line (unchanged).
    INSERT INTO @orders (
         wh_id
        ,order_number
        ,ship_to_code
        ,item_department
    )
    SELECT
         orm.wh_id
        ,orm.order_number
        ,orm.ship_to_code
        ,'Produce' AS item_department
    FROM t_order orm WITH (NOLOCK)
    INNER JOIN t_lookup lkp WITH (NOLOCK)
        ON lkp.source = 't_order'
        AND lkp.lookup_type = 'TYPE'
        AND lkp.locale_id = '1033'
        AND lkp.lookup_id = orm.type_id
    WHERE 1=1
        AND orm.wh_id = @in_wh_id
        AND lkp.description = 'Sales Orders'
        AND orm.promised_date = @promise_date
        AND NOT EXISTS (
            SELECT 1
            FROM t_afo_wave_detail awd WITH (NOLOCK)
            WHERE awd.wh_id = orm.wh_id
              AND awd.order_number = orm.order_number
        )
        AND EXISTS (
            SELECT 1
            FROM t_order_detail od2 WITH (NOLOCK)
            INNER JOIN t_item_master im2 WITH (NOLOCK)
                ON im2.wh_id = od2.wh_id
                AND im2.item_number = od2.item_number
            WHERE od2.wh_id = orm.wh_id
              AND od2.order_number = orm.order_number
              AND im2.item_department = 'Produce'
        )
        AND NOT EXISTS (
            SELECT 1
            FROM t_order_detail od3 WITH (NOLOCK)
            INNER JOIN t_item_master im3 WITH (NOLOCK)
                ON im3.wh_id = od3.wh_id
                AND im3.item_number = od3.item_number
            WHERE od3.wh_id = orm.wh_id
              AND od3.order_number = orm.order_number
              AND im3.item_department IN ('Meat', 'Seafoods')
        )

    IF NOT EXISTS (SELECT 1 FROM @orders)
        GOTO EXIT_LABEL

    -- Channel Assignment (priority order, last update wins): P < MARKET < PWH < DNP
    UPDATE @orders SET channel = ' P'
    UPDATE t SET channel = 'MARKET' FROM @orders t WHERE EXISTS (SELECT 1 FROM t_order_comment cmt WITH (NOLOCK) WHERE cmt.wh_id = t.wh_id AND cmt.order_number = t.order_number AND cmt.comment_text LIKE '%MARKET%')
    UPDATE t SET channel = 'PWH'    FROM @orders t WHERE EXISTS (SELECT 1 FROM t_order_comment cmt WITH (NOLOCK) WHERE cmt.wh_id = t.wh_id AND cmt.order_number = t.order_number AND cmt.comment_text LIKE '%WHOLESALE%')
    UPDATE t SET channel = 'DNP'    FROM @orders t WHERE EXISTS (SELECT 1 FROM t_order_comment cmt WITH (NOLOCK) WHERE cmt.wh_id = t.wh_id AND cmt.order_number = t.order_number AND cmt.comment_text LIKE '%DNP%')

    IF @in_debug > 0 SELECT * FROM @orders

    -- Wave numbers.  MARKET collapses all ship_to_codes into one wave.
    ;WITH ranks (wh_id, order_number, wave_num)
    AS (
    SELECT wh_id, order_number,
           DENSE_RANK() OVER(ORDER BY
                CASE WHEN channel = 'MARKET' THEN NULL ELSE ship_to_code END,
                class_dept,
                channel
           ) AS wave_num
    FROM @orders
    )
    UPDATE o SET wave_num = r.wave_num
    FROM @orders o
    INNER JOIN ranks r ON o.wh_id = r.wh_id AND o.order_number = r.order_number

    IF @in_debug > 0 SELECT * FROM @orders ORDER BY wave_num ASC

    ---------------------------------------------------------------------------
    -- NEW: build groups + match to existing N/H produce-domain waves.
    -- ship_to_code is nulled for MARKET groups so they collapse like the build.
    ---------------------------------------------------------------------------
    INSERT INTO @groups (wave_num, channel, ship_to_code)
    SELECT wave_num, channel,
           CASE WHEN channel = 'MARKET' THEN NULL ELSE MIN(ship_to_code) END
    FROM @orders
    GROUP BY wave_num, channel

    ;WITH wave_orders AS (
        SELECT awd.wave_id, awd.wh_id, awd.order_number, orm.ship_to_code
        FROM t_wave_master wm WITH (NOLOCK)
        JOIN t_afo_wave_detail awd WITH (NOLOCK)
            ON awd.wh_id = wm.wh_id AND awd.wave_id = wm.wave_id
        JOIN t_order orm WITH (NOLOCK)
            ON orm.wh_id = awd.wh_id AND orm.order_number = awd.order_number
        WHERE wm.wh_id = @in_wh_id
          AND wm.status IN (N'N', N'H')
          AND orm.promised_date = @promise_date
    ),
    wave_dept AS (   -- domain guard: has a Produce line, no Meat/Seafoods line
        SELECT wo.wave_id,
            MAX(CASE WHEN itm.item_department = 'Produce' THEN 1 ELSE 0 END) AS has_produce,
            MAX(CASE WHEN itm.item_department IN ('Meat','Seafoods') THEN 1 ELSE 0 END) AS has_blocked
        FROM wave_orders wo
        JOIN t_order_detail od WITH (NOLOCK)
            ON od.wh_id = wo.wh_id AND od.order_number = wo.order_number
        JOIN t_item_master itm WITH (NOLOCK)
            ON itm.wh_id = od.wh_id AND itm.item_number = od.item_number
        GROUP BY wo.wave_id
    ),
    wave_chan AS (   -- per-wave channel, same precedence as assignment above
        SELECT wo.wave_id, wo.ship_to_code, channel = CASE
            WHEN MAX(CASE WHEN cmt.comment_text LIKE '%DNP%'       THEN 1 ELSE 0 END)=1 THEN 'DNP'
            WHEN MAX(CASE WHEN cmt.comment_text LIKE '%WHOLESALE%' THEN 1 ELSE 0 END)=1 THEN 'PWH'
            WHEN MAX(CASE WHEN cmt.comment_text LIKE '%MARKET%'    THEN 1 ELSE 0 END)=1 THEN 'MARKET'
            ELSE ' P' END
        FROM wave_orders wo
        LEFT JOIN t_order_comment cmt WITH (NOLOCK)
            ON cmt.wh_id = wo.wh_id AND cmt.order_number = wo.order_number
        GROUP BY wo.wave_id, wo.ship_to_code
    )
    UPDATE g
    SET existing_wave_id = x.wave_id
    FROM @groups g
    CROSS APPLY (
        SELECT TOP 1 wc.wave_id
        FROM wave_chan wc
        JOIN wave_dept wd ON wd.wave_id = wc.wave_id
                         AND wd.has_produce = 1 AND wd.has_blocked = 0
        WHERE ISNULL(wc.channel,'~') = ISNULL(g.channel,'~')
          AND ( g.channel = 'MARKET'
                OR ISNULL(wc.ship_to_code,'~') = ISNULL(g.ship_to_code,'~') )
        ORDER BY wc.wave_id DESC
    ) x

    ;WITH nr AS (
        SELECT wave_num, ROW_NUMBER() OVER (ORDER BY wave_num) AS rn
        FROM @groups WHERE existing_wave_id IS NULL
    )
    UPDATE g SET new_rank = nr.rn
    FROM @groups g JOIN nr ON nr.wave_num = g.wave_num

    SELECT @new_cnt = COUNT(*) FROM @groups WHERE existing_wave_id IS NULL

    IF @in_debug > 0 SELECT '@groups after match' AS dbg, * FROM @groups ORDER BY wave_num

    ---------------------------------------------------------------------------
    -- Seed acquisition (only for groups needing a new wave)
    ---------------------------------------------------------------------------
    BEGIN TRANSACTION

    EXEC @lock_result = sp_getapplock
         @Resource    = @in_wh_id
        ,@LockMode    = 'Exclusive'
        ,@LockOwner   = 'Transaction'
        ,@LockTimeout = 30000

    IF @lock_result < 0
    BEGIN
        ROLLBACK TRANSACTION
        GOTO EXIT_LABEL
    END

    IF @new_cnt > 0
    BEGIN
        UPDATE t_whse_control WITH (ROWLOCK)
        SET
             @wave_seed  = CASE WHEN c1 <> @today_str THEN 1 ELSE next_value END
            ,@wave_id    = c2 + @today_str + '-'
            ,next_value  = CASE WHEN c1 <> @today_str THEN 1 + @new_cnt
                                ELSE next_value + @new_cnt END
            ,c1          = @today_str
        WHERE wh_id = @in_wh_id
          AND control_type = 'AUTO_WAVE_GEN'

        WAVE_NUM_GET:

        UPDATE g
        SET wave_id = LEFT(
                @wave_id
                + RIGHT('000' + CONVERT(NVARCHAR(10), @wave_seed + new_rank - 1), 3)
                + ISNULL(LTRIM(RTRIM(LEFT(channel, 6))), '')
              , 30)
        FROM @groups g
        WHERE existing_wave_id IS NULL

        IF EXISTS (
            SELECT 1
            FROM @groups g
            INNER JOIN t_wave_master wm WITH (NOLOCK)
                ON wm.wh_id = @in_wh_id AND wm.wave_id = g.wave_id
            WHERE g.existing_wave_id IS NULL
        )
        BEGIN
            UPDATE @groups SET wave_id = NULL WHERE existing_wave_id IS NULL
            UPDATE t_whse_control
            SET next_value = next_value + @new_cnt
            WHERE wh_id = @in_wh_id AND control_type = 'AUTO_WAVE_GEN'

            SELECT @wave_seed = next_value - @new_cnt + 1
            FROM t_whse_control
            WHERE wh_id = @in_wh_id AND control_type = 'AUTO_WAVE_GEN'

            GOTO WAVE_NUM_GET
        END

        INSERT INTO t_wave_master (wave_id, wh_id, earliest_ship_date, latest_ship_date)
        SELECT wave_id, @in_wh_id, GETDATE(), GETDATE()
        FROM @groups WHERE existing_wave_id IS NULL
    END

    UPDATE @groups SET wave_id = existing_wave_id WHERE existing_wave_id IS NOT NULL

    EXEC sp_releaseapplock @Resource = @in_wh_id, @LockOwner = 'Transaction'
    COMMIT TRANSACTION

    INSERT INTO @waves (wave_num, wave_id)
    SELECT wave_num, wave_id FROM @groups

    IF @in_debug > 0 SELECT '@waves' AS dbg, * FROM @waves

    ---------------------------------------------------------------------------
    -- Order assignment loop (unchanged)
    ---------------------------------------------------------------------------
    SELECT @wave_id = NULL, @order_number = NULL, @wave_num = NULL

    WAVE_LOOP:

    SELECT TOP 1 @wave_id = wave_id, @wave_num = wave_num
    FROM @waves
    WHERE wave_num > ISNULL(@wave_num, 0)
    ORDER BY wave_num ASC

    IF @@ROWCOUNT = 0
        GOTO END_WAVING

    IF @in_debug > 0 SELECT @wave_id, @wave_num

    ORDER_LOOP:

    SELECT TOP 1 @order_number = order_number
    FROM @orders
    WHERE wave_num = @wave_num

    IF @@ROWCOUNT = 0
        GOTO WAVE_LOOP

    IF @in_debug > 0 SELECT @order_number

    ---------------------------------------------------------------------------
    -- RELEASE-RACE GUARD: usp_afo_add_all_order_data throws if the target wave
    -- is no longer holdable.  If the wave has stopped being N/H since detection
    -- (e.g. released by usp_job_autorelease_waves_produce between detection and
    -- the attach), allocate ONE fresh wave for the remaining orders of this
    -- group and repoint to it; the original wave keeps whatever orders it had.
    -- Fires at most once per group.
    ---------------------------------------------------------------------------
    IF NOT EXISTS (
        SELECT 1 FROM t_wave_master WITH (NOLOCK)
        WHERE wh_id = @in_wh_id AND wave_id = @wave_id AND status IN (N'N', N'H')
    )
    BEGIN
        IF @in_debug > 0 SELECT 'GUARD: wave no longer N/H' AS dbg, @wave_id AS released_wave

        SELECT @guard_channel = channel FROM @groups WHERE wave_num = @wave_num

        BEGIN TRANSACTION

        EXEC @lock_result = sp_getapplock
             @Resource    = @in_wh_id
            ,@LockMode    = 'Exclusive'
            ,@LockOwner   = 'Transaction'
            ,@LockTimeout = 30000

        IF @lock_result >= 0
        BEGIN
            UPDATE t_whse_control WITH (ROWLOCK)
            SET
                 @wave_seed  = CASE WHEN c1 <> @today_str THEN 1 ELSE next_value END
                ,@guard_pfx  = c2 + @today_str + '-'
                ,next_value  = CASE WHEN c1 <> @today_str THEN 2 ELSE next_value + 1 END
                ,c1          = @today_str
            WHERE wh_id = @in_wh_id AND control_type = 'AUTO_WAVE_GEN'

            GUARD_SEED_RETRY:

            SET @new_wave_id = LEFT(
                    @guard_pfx
                    + RIGHT('000' + CONVERT(NVARCHAR(10), @wave_seed), 3)
                    + ISNULL(LTRIM(RTRIM(LEFT(@guard_channel, 6))), '')
                  , 30)

            IF EXISTS (SELECT 1 FROM t_wave_master WITH (NOLOCK)
                       WHERE wh_id = @in_wh_id AND wave_id = @new_wave_id)
            BEGIN
                UPDATE t_whse_control SET next_value = next_value + 1
                WHERE wh_id = @in_wh_id AND control_type = 'AUTO_WAVE_GEN'
                SELECT @wave_seed = next_value
                FROM t_whse_control
                WHERE wh_id = @in_wh_id AND control_type = 'AUTO_WAVE_GEN'
                GOTO GUARD_SEED_RETRY
            END

            INSERT INTO t_wave_master (wave_id, wh_id, earliest_ship_date, latest_ship_date)
            VALUES (@new_wave_id, @in_wh_id, GETDATE(), GETDATE())

            EXEC sp_releaseapplock @Resource = @in_wh_id, @LockOwner = 'Transaction'
            COMMIT TRANSACTION

            UPDATE @waves SET wave_id = @new_wave_id WHERE wave_num = @wave_num
            SET @wave_id = @new_wave_id
        END
        ELSE
        BEGIN
            -- Could not acquire the lock; abandon the guard and let the attach
            -- proceed (worst case reverts to pre-guard behavior for this order).
            ROLLBACK TRANSACTION
        END
    END

    EXECUTE usp_afo_add_all_order_data
         @order_number
        ,@in_wh_id
        ,@wave_id
        ,NULL
        ,NULL

    DELETE @orders WHERE order_number = @order_number

    GOTO ORDER_LOOP

    END_WAVING:

END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION

    SET @v_nSysErrorNum = ERROR_NUMBER();
    SET @v_vchMsg = N'A SQL error occured while processing.';
    SET @v_vchMsg = @v_vchMsg + N' SQL Error = ' + ERROR_MESSAGE();
    GOTO ERROR_HANDLER;
END CATCH

GOTO EXIT_LABEL;

ERROR_HANDLER:
    IF @v_nSysErrorNum = 1205
        SET @v_vchMsg = N'Procedure: ' + @c_vchObjName + N': Line Number ' + CONVERT(NVARCHAR(50), @c_nErrorLineOffSet) + N': ' + N'Deadlock error: 40001 ' + @v_vchMsg;
    ELSE
        SET @v_vchMsg = N'Procedure: ' + @c_vchObjName + N': Line Number ' + CONVERT(NVARCHAR(50), @c_nErrorLineOffSet) + N': ' + @v_vchMsg;

    THROW 50000, @v_vchMsg, 1;

EXIT_LABEL:
RETURN;
