
CREATE PROCEDURE [dbo].[usp_rcpt_ship_reconcile]
@in_vchWarehouse      NVARCHAR(20),
@in_vchShipmentNumber NVARCHAR(60),
@in_vchUserID         NVARCHAR(10),
@out_vchMessage       NVARCHAR(200) OUTPUT -- Contains "SUCCESS" or the message to be displayed.
AS

-- ************************************************************************************************
-- Stored Procedure: usp_rcpt_ship_reconcile
-- ************************************************************************************************
-- Database Name:  WMS
-- Database User Name:  dbo
-- ************************************************************************************************
--
--  The purpose of this stored procedure is to reconcile all Shipments.
--
--  Notes:
--
--  Output:
--  outMessage - Message
--
--  Uses:
--  Tables - t_rcpt_ship, t_rcpt_ship_po_detail
--
--  Target:
--  SQL Server
--
--  Version Control
--  Version      Date Modified      Modified By      Description of Change
--  [1.1]        05-15-2020         enVista\DO       Auto-close the PO if it is fully received
--  [1.2]		 02-07-2023			AMW              Update status to 'C' on received ASN
--  [1.3]        10-03-2025         JR               Require a BOL image before reconciling
--
-- ************************************************************************************************
--      Copyright HighJump.  All Rights Reserved.  HighJump is a trademark of HighJump Software Inc.
--      For a complete copyright notice, see "HighJump Advantage Application Database Installation Guide".
-- ************************************************************************************************


DECLARE
    -- Error handling variables
    @c_vchObjName           NVARCHAR(30), -- The name that uniquely tags this object.
    @v_vchSqlErrorNumber    NVARCHAR(50),
    @v_nRowCount            INTEGER,
    @v_vchMessage           NVARCHAR(500),
    @v_nReturn              INTEGER,

    -- Local Variables
    @v_nCount               INTEGER,
    @v_chStatus             NCHAR(1),
    @v_vchItem              NVARCHAR(30),
    @v_nSeq                 INTEGER,
	-- Added as a part of version 1.1
	@i                      INTEGER,
	@m                      INTEGER,
	@v_vchPoNumber          NVARCHAR(30)
	-- End 1.1

    -- Tables
    DECLARE @tblItems TABLE
        (
        seq          INTEGER IDENTITY(1,1),
        item_number  NVARCHAR(30),
        PRIMARY KEY CLUSTERED (seq)
        )

	-- Table @po added as part of 1.1 Change
	DECLARE @po TABLE
		(
		id        INT IDENTITY(1,1),
		po_number NVARCHAR(30)
		)
	-- End 1.1

    SET NOCOUNT ON

    -- Set Constants
    SET @c_vchObjName = 'usp_rcpt_ship_reconcile'

    -- Intialize Variables
    SET @out_vchMessage = 'SUCCESS'
    SET @v_nSeq         = 1

    SELECT @v_chStatus = status
    FROM t_rcpt_ship
    WHERE   shipment_number = @in_vchShipmentNumber
        AND wh_id           = @in_vchWarehouse

    SELECT @v_vchSqlErrorNumber = @@ERROR, @v_nRowCount = @@ROWCOUNT
    IF @v_vchSqlErrorNumber <> 0
    BEGIN
        SET @out_vchMessage = 'A SQL error occured while retrieving status from t_rcpt_ship.'
        GOTO ERROR_HANDLER
    END
    IF @v_nRowCount = 0
    BEGIN
        SET @out_vchMessage = 'Shipment [' + @in_vchShipmentNumber + '] does not exist.'
        GOTO ERROR_HANDLER
    END

    -- Check Shipment status
    IF @v_chStatus <> 'C'
    BEGIN
        SET @out_vchMessage = 'Shipment [' + @in_vchShipmentNumber + '] not completed or has been reconciled.'
        GOTO EXIT_LABEL
    END

		    ------------------------------------------------------------------
    -- Require a BOL image before reconciling  JR 10/3/25
    ------------------------------------------------------------------

	IF EXISTS (
		SELECT 1
		FROM t_whse_control WITH (NOLOCK)
		WHERE wh_id = @in_vchWarehouse
		  AND control_type = 'BOL_REQ'
		  AND TRY_CAST(next_value AS int) = 1
	)
	BEGIN
		IF NOT EXISTS (
			SELECT 1
			FROM t_rcpt_ship_image_hm WITH (NOLOCK)
			WHERE wh_id = @in_vchWarehouse
			  AND shipment_number = @in_vchShipmentNumber
			  AND DATALENGTH(bol_image) > 0
		)
		BEGIN
			SET @out_vchMessage = 'Shipment [' + @in_vchShipmentNumber
								  + '] has no BOL image. Please upload the BOL before reconciling.';
			GOTO ERROR_HANDLER;
		END
	END

	-- STS 20220613
	-- Check inventory not on fork
    IF EXISTS
	(	SELECT 1
		FROM t_stored_item sto WITH (NOLOCK)
		INNER JOIN t_location loc WITH (NOLOCK)
			ON sto.wh_id = loc.wh_id
			AND sto.location_id = loc.location_id
		WHERE sto.wh_id = @in_vchWarehouse
		AND sto.shipment_number = @in_vchShipmentNumber
		AND loc.[type] = 'F' )
    BEGIN
        SET @out_vchMessage = 'Shipment [' + @in_vchShipmentNumber + '] has inventory on fork.'
        GOTO EXIT_LABEL
    END

    INSERT INTO @tblItems
    (
        item_number
    )
    SELECT DISTINCT item_number
    FROM t_rcpt_ship_po_detail
    WHERE   shipment_number = @in_vchShipmentNumber
        AND wh_id           = @in_vchWarehouse
        AND status          = 'O'

    SELECT @v_vchSqlErrorNumber = @@ERROR, @v_nRowCount = @@ROWCOUNT
    IF @v_vchSqlErrorNumber <> 0
    BEGIN
        SET @out_vchMessage   = 'A SQL error occured while retrieving items from t_rcpt_ship_po_detail'
        GOTO ERROR_HANDLER
    END
    IF @v_nRowCount = 0
    BEGIN
        SET @out_vchMessage = 'No items to reconcile for Shipment Number [' + @in_vchShipmentNumber + '].'
        GOTO EXIT_LABEL
    END


    -- Set v_nCount because v_nRowCount will be used again.
    SET @v_nCount = @v_nRowCount

    WHILE @v_nSeq <= @v_nCount
    BEGIN
        SELECT @v_vchItem = item_number
        FROM @tblItems
        WHERE seq = @v_nSeq

        SELECT @v_vchSqlErrorNumber = @@ERROR, @v_nRowCount = @@ROWCOUNT
        IF @v_vchSqlErrorNumber <> 0
        BEGIN
            SET @out_vchMessage   = 'A SQL error occured while retrieving an item from @tblItems.'
            GOTO ERROR_HANDLER
        END
        IF @v_nRowCount = 0
        BEGIN
            BREAK
        END

        EXECUTE usp_rcpt_ship_reconcile_item @in_vchWarehouse, @in_vchShipmentNumber, @v_vchItem, @in_vchUserID, 0, @v_vchMessage OUTPUT

        SELECT @v_vchSqlErrorNumber = @@ERROR
        IF @v_vchSqlErrorNumber <> 0
        BEGIN
            SET @out_vchMessage = 'A SQL error occured while executing usp_rcpt_ship_reconcile_item.'
            GOTO ERROR_HANDLER
        END

        IF @v_vchMessage <> 'SUCCESS'
        BEGIN
            SET @out_vchMessage = @v_vchMessage
            GOTO ERROR_HANDLER
        END

        SET @v_nSeq = @v_nSeq + 1
    END

	--Added 05-15-2020: Auto-Close PO if it is fully received
	INSERT INTO @po
	SELECT
		DISTINCT po_number
	FROM t_rcpt_ship_po WITH(NOLOCK)
	WHERE
		wh_id = @in_vchWarehouse
		AND shipment_number = @in_vchShipmentNumber

	SET @i = 1

	SELECT @m = MAX(id)
	FROM @po

	WHILE @i <= @m
	BEGIN
		SELECT
			@v_vchPoNumber = po_number
		FROM @po
		WHERE
			id = @i

			--IF @v_vchPoNumber IS NOT NULL
			--BEGIN
				-- Added 02/07/2023: Update status to 'C' for received ASN
				--UPDATE t_asn_detail
				--SET status = 'C'
				--WHERE
					--po_number = @v_vchPoNumber -- @in_po_number
					--AND wh_id = @in_vchWarehouse

				--UPDATE t_asn_master
				--SET status = 'C'
				--FROM t_asn_master asn
				--INNER JOIN t_po_master pom
					--on pom.asn_number = asn.asn_number
				--WHERE
					--pom.po_number = @v_vchPoNumber -- @in_po_number
			--END

		IF NOT EXISTS (
					SELECT
						COUNT(1)
					FROM t_po_detail pod WITH(NOLOCK)
					INNER JOIN  t_rcpt_ship_po_detail rcp WITH(NOLOCK)
						ON rcp.wh_id = pod.wh_id
						AND rcp.po_number = pod.po_number
						AND rcp.item_number = pod.item_number
					WHERE
						pod.po_number = @v_vchPoNumber
						AND pod.wh_id = @in_vchWarehouse
						AND rcp.status = 'R'
					GROUP BY
						pod.item_number
					HAVING
						SUM(pod.qty) > sum(rcp.received_qty)
					)
		BEGIN
			UPDATE t_po_master
			SET status = 'C'
			WHERE
				po_number = @v_vchPoNumber
				AND wh_id = @in_vchWarehouse
		END

		SET @i = @i + 1
	END
	-- End change 05-15-2020

    SET @out_vchMessage = 'SUCCESS'

    GOTO EXIT_LABEL

-----------------------------------------------------------------------------------
--                            Error Handling
-----------------------------------------------------------------------------------
ERROR_HANDLER:

    SET @out_vchMessage = @c_vchObjName + ': ' + @out_vchMessage + '. SQL Error ['
                          + @v_vchSqlErrorNumber + '].'

-----------------------------------------------------------------------------------
--                            Exit the Process
-----------------------------------------------------------------------------------
EXIT_LABEL:

    RETURN
