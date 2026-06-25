-- DEPLOYMENT: ALTER PROCEDURE usp_job_autorelease_waves_produce
-- Author: Joshua Ross
-- Date:   2026-05-21
-- Change log entries:
--   2026-05-21  Joshua Ross  Revised:
--                            * Per-order Produce qualifier (HIGH-1B)
--                            * Audit logging to t_autorelease_log (HIGH-2)
--                            * Channel filter via t_order_comment + wave_id
--                              suffix (combined OR logic) (HIGH-3)
--                            * Sales Orders type filter for symmetry with
--                              autowave (GAP-#2)
--                            * Single-pass CTE for dept aggregation (MEDIUM-1)
--                            * One deadlock retry per wave (MEDIUM-3)
--                            * Removed dead ELSE branch on @v_vchOutMsg
--                            * Status 'A' exclusion documented (MEDIUM-4)

CREATE PROCEDURE [dbo].[usp_job_autorelease_waves_produce]
      @in_wh_id                 NVARCHAR(20)
    , @in_vchPriority           NVARCHAR(10)  = N'5'
    , @in_nWorkersRequired      INTEGER       = 0
    , @in_bIncludeHold          TINYINT       = 0
    , @in_debug                 TINYINT       = 0
AS
/*
    PURPOSE:
        Automatically releases all unreleased Produce waves for a given warehouse,
        excluding MARKET and DNP channel waves which require manual release.
        A wave qualifies as a Produce wave when EVERY ORDER on it contains at
        least one Produce item AND NO ORDER contains a Meat or Seafoods item.

        Channels released:  P, PWH
        Channels excluded:  MARKET, DNP (detected via wave_id suffix OR
                            t_order_comment scan; either signal excludes).

        Status filter:
            'N' / 'E'    - always eligible
            'H'          - eligible only when @in_bIncludeHold = 1
            'A'          - intentionally excluded; anomaly/manual-review state
            'R'          - already released

        Every run writes a START + per-wave + SUMMARY rows to t_autorelease_log.

    INPUT:
        @in_wh_id            - Warehouse ID to process.
        @in_vchPriority      - Work priority passed to usp_afo_release_wave. Default '5'.
        @in_nWorkersRequired - Workers required passed to usp_afo_release_wave. Default 0.
        @in_bIncludeHold     - 0 (default) = only release status 'N' and 'E' waves.
                               1 = also release 'H' (Hold) waves.
        @in_debug            - 0 = silent; 1 = print diagnostic output.

    KILL SWITCH:
        Requires t_whse_control row:
            wh_id        = @in_wh_id
            control_type = 'AUTOREL_PROD_ENABLE'
            next_value   = 1
        Missing or zero row -> exits cleanly, writes SKIPPED_DISABLED log row.

    CONCURRENCY:
        sp_getapplock scoped to '<wh_id>_PRODUCE_RELEASE'. Lock failure -> exits
        cleanly with SKIPPED_LOCKED log row.

    TARGET: SQL Server
*/

SET NOCOUNT ON;

DECLARE
      @c_vchObjName             uddt_obj_name
    , @v_nSysErrorNum           INTEGER
    , @v_vchMsg                 uddt_output_msg
    , @c_nErrorLineOffset       INTEGER

DECLARE
      @wave_id                  NVARCHAR(20)
    , @earliest_ship_date       DATETIME
    , @latest_ship_date         DATETIME
    , @v_vchOutMsg              NVARCHAR(500)
    , @v_nWaveCount             INTEGER
    , @v_nReleasedCount         INTEGER
    , @v_nErrorCount            INTEGER
    , @v_nLockResult            INTEGER
    , @v_vchLockResource        NVARCHAR(50)
    , @v_nRetryDone             TINYINT
    , @run_id                   UNIQUEIDENTIFIER
    , @run_start                DATETIME

SET @c_vchObjName       = N'usp_job_autorelease_waves_produce';
SET @v_vchMsg           = N'NONE';
SET @v_nSysErrorNum     = 0;
SET @c_nErrorLineOffset = 9;
SET @v_nReleasedCount   = 0;
SET @v_nErrorCount      = 0;
SET @v_vchLockResource  = @in_wh_id + N'_PRODUCE_RELEASE';
SET @run_id             = NEWID();
SET @run_start          = GETDATE();

DECLARE @waves TABLE (
      id                    INT IDENTITY(1,1)
    , wave_id               NVARCHAR(20)
    , earliest_ship_date    DATETIME
    , latest_ship_date      DATETIME
)

-- Always log the run start so we know the job fired even if nothing qualifies.
INSERT INTO dbo.t_autorelease_log (run_id, run_start, wh_id, action, msg)
VALUES (@run_id, @run_start, @in_wh_id, 'START',
        N'Priority=' + ISNULL(@in_vchPriority,'') +
        N' Workers=' + CONVERT(NVARCHAR(10), @in_nWorkersRequired) +
        N' IncludeHold=' + CONVERT(NVARCHAR(1), @in_bIncludeHold));

BEGIN TRY

    -- Kill switch
    IF NOT EXISTS (
        SELECT 1
        FROM t_whse_control WITH (NOLOCK)
        WHERE wh_id        = @in_wh_id
          AND control_type = 'AUTOREL_PROD_ENABLE'
          AND next_value   = 1
    )
    BEGIN
        INSERT INTO dbo.t_autorelease_log (run_id, run_start, wh_id, action, msg)
        VALUES (@run_id, @run_start, @in_wh_id, 'SKIPPED_DISABLED',
                N'AUTOREL_PROD_ENABLE not set to 1');
        GOTO EXIT_LABEL
    END

    -- App lock
    BEGIN TRANSACTION;

    EXEC @v_nLockResult = sp_getapplock
          @Resource     = @v_vchLockResource
        , @LockMode     = 'Exclusive'
        , @LockOwner    = 'Transaction'
        , @LockTimeout  = 0
        , @DbPrincipal  = 'public';

    IF @v_nLockResult < 0
    BEGIN
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        INSERT INTO dbo.t_autorelease_log (run_id, run_start, wh_id, action, msg)
        VALUES (@run_id, @run_start, @in_wh_id, 'SKIPPED_LOCKED',
                N'sp_getapplock result=' + CONVERT(NVARCHAR(10), @v_nLockResult));
        GOTO EXIT_LABEL
    END

    /* Single-pass aggregate: per-order Produce coverage, wave-level Meat/Seafoods,
       wave-level MARKET/DNP comment, with Sales-Orders type filter.

       Status 'A' is intentionally NOT included (anomaly/manual-review state).
       Status 'R' is already released. */
    ;WITH order_dept AS (
        SELECT
              awd.wh_id
            , awd.wave_id
            , awd.order_number
            , MAX(CASE WHEN itm.item_department = 'Produce'            THEN 1 ELSE 0 END) AS order_has_produce
            , MAX(CASE WHEN itm.item_department IN ('Meat','Seafoods')  THEN 1 ELSE 0 END) AS order_has_blocked
        FROM t_afo_wave_detail awd WITH (NOLOCK)
        JOIN t_order_detail    ord WITH (NOLOCK)
            ON ord.wh_id        = awd.wh_id
           AND ord.order_number = awd.order_number
        JOIN t_item_master     itm WITH (NOLOCK)
            ON itm.wh_id       = ord.wh_id
           AND itm.item_number = ord.item_number
        JOIN t_order           orm WITH (NOLOCK)
            ON orm.wh_id        = ord.wh_id
           AND orm.order_number = ord.order_number
        JOIN t_lookup          lkp WITH (NOLOCK)
            ON lkp.source       = 't_order'
           AND lkp.lookup_type  = 'TYPE'
           AND lkp.locale_id    = '1033'
           AND lkp.lookup_id    = orm.type_id
           AND lkp.description  = 'Sales Orders'
        WHERE awd.wh_id = @in_wh_id
        GROUP BY awd.wh_id, awd.wave_id, awd.order_number
    ),
    wave_channel AS (
        -- Source-of-truth comment scan, mirrors autowave's channel detection.
        SELECT
              awd.wh_id
            , awd.wave_id
            , MAX(CASE
                    WHEN cmt.comment_text LIKE N'%MARKET%' THEN 1
                    WHEN cmt.comment_text LIKE N'%DNP%'    THEN 1
                    ELSE 0
                  END) AS is_market_or_dnp
        FROM t_afo_wave_detail awd WITH (NOLOCK)
        JOIN t_order_comment   cmt WITH (NOLOCK)
            ON cmt.wh_id        = awd.wh_id
           AND cmt.order_number = awd.order_number
        WHERE awd.wh_id = @in_wh_id
        GROUP BY awd.wh_id, awd.wave_id
    ),
    wave_dept AS (
        SELECT
              wh_id
            , wave_id
            , MIN(order_has_produce) AS all_orders_have_produce
            , MAX(order_has_blocked) AS any_order_has_blocked
        FROM order_dept
        GROUP BY wh_id, wave_id
    )
    INSERT INTO @waves (wave_id, earliest_ship_date, latest_ship_date)
    SELECT
          wm.wave_id
        , wm.earliest_ship_date
        , wm.latest_ship_date
    FROM t_wave_master wm WITH (NOLOCK)
    JOIN wave_dept     wd ON wd.wh_id = wm.wh_id AND wd.wave_id = wm.wave_id
    LEFT JOIN wave_channel wc
        ON wc.wh_id   = wm.wh_id
       AND wc.wave_id = wm.wave_id
    WHERE wm.wh_id = @in_wh_id
      AND (
              wm.status IN (N'N', N'E')
           OR (@in_bIncludeHold = 1 AND wm.status = N'H')
          )
      AND wd.all_orders_have_produce = 1
      AND wd.any_order_has_blocked   = 0
      -- Combined channel filter: either signal excludes.
      AND ISNULL(wc.is_market_or_dnp, 0) = 0   -- current-state: t_order_comment scan
      AND wm.wave_id NOT LIKE N'%MARKET'       -- durable: wave-build-time suffix
      AND wm.wave_id NOT LIKE N'%DNP'
    ORDER BY wm.wave_id

    SET @v_nWaveCount = @@ROWCOUNT

    EXEC sp_releaseapplock
          @Resource    = @v_vchLockResource
        , @LockOwner   = 'Transaction'
        , @DbPrincipal = 'public';

    COMMIT TRANSACTION;

    IF @in_debug > 0
        SELECT 'Produce waves to release' AS info, @v_nWaveCount AS wave_count

    IF @v_nWaveCount = 0
        GOTO EXIT_LABEL

    /* Wave release loop. Each wave is isolated; one deadlock retry permitted. */
    RELEASE_LOOP:

    SELECT TOP 1
          @wave_id             = wave_id
        , @earliest_ship_date  = earliest_ship_date
        , @latest_ship_date    = latest_ship_date
    FROM @waves
    ORDER BY id ASC

    IF @@ROWCOUNT = 0
        GOTO EXIT_LABEL

    SET @v_nRetryDone = 0

    RETRY_RELEASE:

    IF @in_debug > 0
        PRINT N'Releasing Produce wave: ' + @wave_id
            + CASE WHEN @v_nRetryDone = 1 THEN N' (retry)' ELSE N'' END

    SET @v_vchOutMsg = N'NONE'

    BEGIN TRY
        EXECUTE usp_afo_release_wave
              @in_vchWarehouseId        = @in_wh_id
            , @in_vchWaveId             = @wave_id
            , @in_vchPriority           = @in_vchPriority
            , @in_nWorkersRequired      = @in_nWorkersRequired
            , @in_dtEarliestShipDate    = @earliest_ship_date
            , @in_dtLatestShipDate      = @latest_ship_date
            , @out_vchMessage           = @v_vchOutMsg OUTPUT

        SET @v_nReleasedCount = @v_nReleasedCount + 1

        INSERT INTO dbo.t_autorelease_log
              (run_id, run_start, wh_id, wave_id, action, msg)
        VALUES (@run_id, @run_start, @in_wh_id, @wave_id, 'RELEASED',
                ISNULL(@v_vchOutMsg, N'SUCCESS'))
    END TRY
    BEGIN CATCH
        DECLARE @err_num INT = ERROR_NUMBER();
        DECLARE @err_msg NVARCHAR(500) = LEFT(ERROR_MESSAGE(), 500);

        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        IF @err_num = 1205 AND @v_nRetryDone = 0
        BEGIN
            SET @v_nRetryDone = 1
            INSERT INTO dbo.t_autorelease_log
                  (run_id, run_start, wh_id, wave_id, action, msg)
            VALUES (@run_id, @run_start, @in_wh_id, @wave_id, 'RETRIED',
                    N'Deadlock 1205 - retrying once: ' + @err_msg)
            WAITFOR DELAY '00:00:01';
            GOTO RETRY_RELEASE;
        END

        SET @v_nErrorCount = @v_nErrorCount + 1

        INSERT INTO dbo.t_autorelease_log
              (run_id, run_start, wh_id, wave_id, action, msg)
        VALUES (@run_id, @run_start, @in_wh_id, @wave_id, 'FAILED',
                CONVERT(NVARCHAR(10), @err_num) + N': ' + @err_msg)

        IF @in_debug > 0
            PRINT N'Wave ' + @wave_id + N' failed: ' + @err_msg
    END CATCH

    DELETE @waves WHERE wave_id = @wave_id

    GOTO RELEASE_LOOP

END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRANSACTION

    SET @v_nSysErrorNum = ERROR_NUMBER();
    SET @v_vchMsg       = N'A SQL error occurred while processing.';
    SET @v_vchMsg       = @v_vchMsg + N' SQL Error = ' + ERROR_MESSAGE();

    INSERT INTO dbo.t_autorelease_log
          (run_id, run_start, wh_id, action, msg)
    VALUES (@run_id, @run_start, @in_wh_id, 'FAILED',
            N'Outer handler: ' + LEFT(@v_vchMsg, 480))

    GOTO ERROR_HANDLER;
END CATCH

GOTO EXIT_LABEL;

ERROR_HANDLER:
    IF @v_nSysErrorNum = 1205
        SET @v_vchMsg = N'Procedure: ' + @c_vchObjName + N': Line Number '
                      + CONVERT(NVARCHAR(50), @c_nErrorLineOffset)
                      + N': Deadlock error: 40001 ' + @v_vchMsg;
    ELSE
        SET @v_vchMsg = N'Procedure: ' + @c_vchObjName + N': Line Number '
                      + CONVERT(NVARCHAR(50), @c_nErrorLineOffset)
                      + N': ' + @v_vchMsg;

EXIT_LABEL:
    INSERT INTO dbo.t_autorelease_log
          (run_id, run_start, wh_id, action, released_count, error_count, msg)
    VALUES (@run_id, @run_start, @in_wh_id, 'SUMMARY',
            @v_nReleasedCount, @v_nErrorCount,
            N'Duration ms=' + CONVERT(NVARCHAR(20), DATEDIFF(MILLISECOND, @run_start, GETDATE())))

    IF @in_debug > 0
    BEGIN
        PRINT N'Produce waves released: ' + CONVERT(NVARCHAR(10), @v_nReleasedCount)
        PRINT N'Errors:                 ' + CONVERT(NVARCHAR(10), @v_nErrorCount)
        PRINT N'Msg:                    ' + @v_vchMsg
    END

RETURN
