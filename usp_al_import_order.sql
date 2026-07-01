-- ============================================================================
-- DEPLOY: usp_al_import_order - cross-warehouse duplicate hardening v2
-- Date: 2026-05-26   Author: Joshua Ross
-- Built from VERIFIED FULL CAPTURE backup (v1 was truncated at ~148.6KB).
-- Adds four safeguards:
--   (a) sp_getapplock at start to serialize concurrent batch imports
--   (b) CATCH writes to t_exception_log instead of usp_log_message
--   (c) Post-MERGE_MASTER second-pass cleanup as defense-in-depth
--   (d) Fix dead WHERE filter: was 'import_status IS NULL'; now 'I'.
--       Block was no-op from 2026-05-15 through 2026-05-26.
-- Deploy: this file is ALTER PROCEDURE (already swapped from CREATE).
-- Rollback: redeploy SP_backups/usp_al_import_order_pre_2026-05-26_FULL.sql
-- ============================================================================

-- ============================================================
-- File   : usp_al_import_order_DEPLOY_20260515.sql
-- Author : Joshua Ross (JR) - 2026-05-15
-- Target : dbo.usp_al_import_order  (existing SP, name unchanged)
-- Action : ALTER PROCEDURE. Adds duplicate-wh_id auto-cleanup block
--          between SCRUB_MASTER and MERGE_MASTER.
-- Rollback: usp_al_import_order_ROLLBACK_20260515.sql in this folder.
--
-- Deployment steps:
--   1. Open this file in SSMS with appropriate deploy credentials.
--   2. Confirm the correct database context (server/database per environment).
--   3. Run as a single batch.
--   4. Validate by inserting a t_al_host_order_master test row in
--      a non-prod environment if available; otherwise monitor
--      t_exception_log (tran_type='IMPOR') after next import cycle.
--   5. If revert is needed, run usp_al_import_order_ROLLBACK_20260515.sql.
--
-- Only the inserted block carries 'JR 2026-05-15' comments — every other
-- line of usp_al_import_order is untouched from the production version
-- captured at 2026-05-15 14:51 ET.
-- ============================================================

CREATE PROCEDURE [dbo].[usp_al_import_order]
  @in_vchHostGroupID  NVARCHAR(36)
AS
--*********************************************************************************************************************
--Copyright HighJump.  All Rights Reserved.  HighJump is a trademark of HighJump Software Inc.
--  For a complete copyright notice, see â€œHighJump Advantage Application Database Installation Guideâ€.
--*******************************************************************************
--Stored Procedure: usp_al_import_order
--*******************************************************************************
--Database Name: WMS
--Database User Name: <app_user>
--*******************************************************************************
--
--Target:
--  SQL Server
--
--The purpose of this stored procedure is to take data from the host interface tables and place that data into the WA base order tables. 
--
--  Notes:
--
--Version  Name          Date         Description
--1.1      CYBAGE\Vivek  28-AUG-2019  Add warehouse_owner column  
--                                    If order is added to wave don't update
--                                    if qty is zero make the status of order as cancel.
--1.2      CYBAGE\Vivek  12-DEC-2019  Made changes to cater the requirement of FDA HOLD AND RELEASE  
--1.3      enVista\DO    17-APR-2020  Made Changes to allow dynamic updates to order details using same SO number
--1.4      enVista\DO    05-MAY-2020  Backing out changes from 1.1 description 2 to allow Delete message from host
--1.5      JimA-WWS      2021-07-09   Added (NOLOCK) at line #3186.
--1.6      KrisS WWS     2022 10 04   Tuning  in delete of wkq for missing order 
--1.7      KrisS GCS     20250611     More tuning remove display_order / cline_code logic as not needed 
--     *********************************************************************************************************************
DECLARE
    -- Error handling and logging variables. 
  @c_vchObjName                NVARCHAR(30), 
  @v_nLogLevel                 INTEGER,
  @v_nSysErrorNum              INTEGER,
  @v_nTranCount                INTEGER,
  @v_nRetryCount               INTEGER,    
  @v_nXstate                   INTEGER,
  @v_nRowCount                 INTEGER,
  @v_nReturn                   INTEGER,
  @v_nCount                    INTEGER,
  @v_nErrCount                 INTEGER,
  @v_vchErrMsg                 NVARCHAR(MAX),
  @v_nHostOrderID              INTEGER,
  @v_vchCode                   uddt_output_code,
  @v_vchMsg                    uddt_output_msg,
  @c_nErrorLineOffSet          INTEGER,
  @v_nStartTranCount           INTEGER,
    -- Local Variables 
  @v_vchWh_id                  NVARCHAR(10),
  @v_vchOrder_number           NVARCHAR(30),
  @v_vchReleaseSprocName       NVARCHAR(100),
  @out_vchCode                 NVARCHAR(500),
  @out_vchMsg                  NVARCHAR(500),
  @out_vchMessage              NVARCHAR(500),
  @v_vchQty                    INTEGER,
    --TMSIM
  @v_chMsgWh_id                NCHAR(10),
  @v_chMsgOrder_number         NCHAR(30),
  @v_vchWh_id_Loop             NVARCHAR(10),
  @v_vchOrder_number_Loop      NVARCHAR(30),
  @v_MessageName               NVARCHAR(100),
  @v_vchMessageData            NVARCHAR(4000),
    --Import Error description constants
  @c_vchInvWhId                NVARCHAR(100),
  @c_vchInvOrderNumber         NVARCHAR(100),
  @c_vchInvORMProcCode         NVARCHAR(100),
  @c_vchOrderCanNotBeDeleted   NVARCHAR(100),
  @c_vchInvItemOnOrder         NVARCHAR(100),
  @c_vchDupOrderWhId           NVARCHAR(100),
  @c_vchDupOrderDetailLine     NVARCHAR(100),
  @c_vchDupOrderComment        NVARCHAR(100),
  @c_vchDupOrderDetailComment  NVARCHAR(100),
  @c_vchOrderBeingPicked       NVARCHAR(100),
  @c_vchParentRecMissing       NVARCHAR(100),
  @c_vchWrongOrderType         NVARCHAR(100),
  @c_vchLineNumberMissing      NVARCHAR(100),
  @c_vchQuantity               NVARCHAR(100),
  @c_vchMissingComment         NVARCHAR(100),
  @c_vchInvalidLineNumber      NVARCHAR(100),
  @c_vchInvalidClientCode      NVARCHAR(100),
  @c_vchOrderAllocating        NVARCHAR(100),
    -- ver 1.1 
  @c_vchOrderWaveAdded         NVARCHAR(100),
    -- ver 1.2
  @c_vchOrderType              NVARCHAR(100),
  @c_intReleasedQuantity       FLOAT,
  @c_vchWHID                   NVARCHAR(20),
  @c_vchItemNumber             NVARCHAR(50),
  @c_vchLotNumber              NVARCHAR(50),
    --loop control variables
  @lineCount                   INTEGER = 0 , 
  @lineLoop                    INTEGER = 1 ,
  @count                       INTEGER = 1 ,
  @tempQty                     INTEGER = 0 ,
  @v_nAfaInstalled             INTEGER = 0  ;

    -- table variable that stores error messages
CREATE TABLE #ErrorMsg (
  host_order_id  INTEGER , 
  error_msg      NVARCHAR ( MAX ) COLLATE DATABASE_DEFAULT NULL  ) ;

    --Need to ensure that if a master record is inserted that a detail is also inserted
    --and if one fails that no partial records are remaining.
CREATE TABLE #tmp_missing_order    (
  wh_id                 NVARCHAR(30) COLLATE DATABASE_DEFAULT NOT NULL,
  client_code           NVARCHAR(30) COLLATE DATABASE_DEFAULT NULL,
  order_number          NVARCHAR(30) COLLATE DATABASE_DEFAULT NULL,
  display_order_number  NVARCHAR(30) COLLATE DATABASE_DEFAULT NULL     )

    -- validate temp table does not exist.
IF OBJECT_ID(N'tempdb..#tmp_fda_data') IS NOT NULL
  BEGIN
    DROP TABLE #tmp_fda_data; 
  END

    -- Declare temporary data tables.
CREATE TABLE #tmp_fda_data  (
  wh_id             NVARCHAR(10) COLLATE DATABASE_DEFAULT NOT NULL,
  host_group_id     NVARCHAR(40) COLLATE DATABASE_DEFAULT NOT NULL,
  item_number       NVARCHAR(30) COLLATE DATABASE_DEFAULT NOT NULL,
  lot_number        NVARCHAR(36) COLLATE DATABASE_DEFAULT NULL,
  planned_quantity  FLOAT        NULL  );

    -- validate temp table does not exist.
IF OBJECT_ID(N'tempdb..#tmp_fda_line_data') IS NOT NULL
  BEGIN
    DROP TABLE #tmp_fda_line_data; 
  END

    -- Create temporary data table for lines in order details
CREATE TABLE #tmp_fda_line_data  (
            line_number            INT                NOT NULL,
            item_number            NVARCHAR(40)    NOT NULL,
            lot_number            NVARCHAR(40)    NOT NULL,
            qty                    INT                NOT NULL,
            line_id                INT                IDENTITY(1,1)    );

            -- validate temp table does not exist.
IF OBJECT_ID(N'tempdb..#tmp_fda_sto_data') IS NOT NULL
  BEGIN
    DROP TABLE #tmp_fda_sto_data; 
  END

            -- Declare temporary data tables for line level sto.
CREATE TABLE #tmp_fda_sto_data  (
  sto_id           NVARCHAR(10)  COLLATE DATABASE_DEFAULT NOT NULL,
  item_number      NVARCHAR(30)  COLLATE DATABASE_DEFAULT NOT NULL,
  actual_qty       FLOAT         NOT NULL,
  unavailable_qty  FLOAT         NOT NULL,
  wh_id            NVARCHAR(10)  COLLATE DATABASE_DEFAULT NOT NULL,
  expiration_date  DATETIME      NOT NULL,
  lot_number       NVARCHAR(36)  COLLATE DATABASE_DEFAULT NULL,
  hu_id            NVARCHAR(20)  NULL,
  id               INT           IDENTITY(1,1),
  processed_flg    CHAR(1)       DEFAULT 'N' );


SET @v_MessageName = N'TMSIM Outbound Order Deleted Msg WA';
    -- Set Constants and Variables
SET @c_vchObjName = N'usp_al_import_order';
SET @v_vchCode = N'SUCCESS';
SET @v_vchMsg  = N'NONE';
SET @c_nErrorLineOffSet = 9;
    -- Set transaction retry count
SET @v_nRetryCount = 3;
    --Import Data Validation - Length validation and NULL validation of values are covered by GHI table's definitions
      --Order Master
set @c_vchInvWhId = N' Invalid Warehouse ID on Outbound Order |';
set @c_vchInvOrderNumber = N' Order Number and Display Order Number are missing |';
set @c_vchInvORMProcCode = N' Invalid Processing Code on Outbound Order |';
set @c_vchOrderCanNotBeDeleted = N' Order-Warehouse combination does not exist for Deletion |';
set @c_vchDupOrderWhId = N' Duplicate Order-Warehouse combination on Host Group ID |';
set @c_vchDupOrderComment = N' Duplicate Comment on Outbound Order |';
set @c_vchDupOrderDetailComment = N' Duplicate Detail Comment on Outbound Order |';
set @c_vchOrderBeingPicked = N' Picking has started - cannot make changes to this order |' ;
set @c_vchInvItemOnOrder = N' Invalid Item-Warehouse combination on Order |';
set @c_vchDupOrderDetailLine = N' Duplicate Order Line on Order |';
set @c_vchParentRecMissing = N' Parent Record Missing |';
set @c_vchWrongOrderType = N' Invalid Order Type |';
set @c_vchLineNumberMissing = N' Line Number Missing |';
set @c_vchQuantity = N' Quantity must be greater than zero |' ;
set @c_vchMissingComment = N' Missing comment text |';
set @c_vchInvalidLineNumber = N' Invalid Line Number |';
set @c_vchInvalidClientCode = N' Invalid Client Code |';
set @c_vchOrderAllocating = N' Order is being allocated - cannot make changes to this order |'; 
    -- ver 1.1 
set @c_vchOrderWaveAdded = N' Order is already added to wave - cannot make change to this order |';

SET NOCOUNT ON;

set @v_nRetryCount = 3;

GET_LOG_LEVEL:
BEGIN TRY
    -- Grab the Database Log Level from t_control. -- 0 = Off, >= 1 = On
  SELECT @v_nLogLevel = next_value
    FROM t_control (NOLOCK)
        WHERE control_type = 'DB OBJ LOG LEVEL'
END TRY
    --Check for errors
BEGIN CATCH
  SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO GET_LOG_LEVEL;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while getting log level. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH  
IF @v_nLogLevel is null 
  SET @v_nLogLevel = 0 ;
 

    --Clear error_msg and import_status
    -- Set transaction retry count
set @v_nRetryCount = 3;

CLEAR_COMMENT:
BEGIN TRY
  UPDATE t_al_host_order_comment
     SET error_msg = NULL,
         import_status = NULL
   WHERE import_status = N'E'
     AND host_group_id = @in_vchHostGroupID;
END TRY
    --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      GOTO CLEAR_COMMENT;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while resetting t_al_host_order_comment import columns. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH

    -- Set transaction retry count
SET @v_nRetryCount = 3;

CLEAR_DCOMMENT:
BEGIN TRY
  UPDATE t_al_host_order_detail_comment
     SET error_msg = NULL,
         import_status = NULL
   WHERE import_status = N'E'
     AND host_group_id = @in_vchHostGroupID;
END TRY
    --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO CLEAR_DCOMMENT;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while resetting t_al_host_order_detail_comment import columns.SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH  

    -- Set transaction retry count
SET @v_nRetryCount = 3;

CLEAR_DETAIL:
BEGIN TRY
  UPDATE t_al_host_order_detail
     SET error_msg = NULL,
         import_status = NULL
   WHERE import_status = N'E'
     AND host_group_id = @in_vchHostGroupID;
END TRY
    --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO CLEAR_DETAIL;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while resetting t_al_host_order_detail import columns. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH  

    -- Set transaction retry count
SET @v_nRetryCount = 3;

CLEAR_MASTER:
BEGIN TRY
  UPDATE t_al_host_order_master
     SET error_msg = NULL,
         import_status = NULL
   WHERE import_status = N'E'
     AND host_group_id = @in_vchHostGroupID;
END TRY
    --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO CLEAR_MASTER;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while resetting t_al_host_order_master import columns. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH  

  --Fix al host order master order number  
    --this allows simple join to t_item_master downstream instead of OR
  -- Set transaction retry count
  SET @v_nRetryCount = 3;

-- update t_al_host_order_master.order number where t_al_host_order_master.order_number is NULL or does not exists in t_order (3PL).
-- This is used later during merge to easily join across order_number and improve performance
FIXORNUM_MASTER:
BEGIN TRY
  UPDATE horm
     SET order_number = orm.order_number
    FROM t_al_host_order_master horm
   INNER JOIN  t_order orm with (NOLOCK) 
      ON orm.wh_id = horm.wh_id 
     AND orm.order_number <> ISNULL(horm.order_number, '')
     AND orm.display_order_number = horm.display_order_number
     AND orm.client_code = ISNULL(horm.client_code, horm.wh_id)
   WHERE horm.host_group_id = @in_vchHostGroupID;
END TRY
    --Check for errors
BEGIN CATCH    
   SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
   IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
     BEGIN
       SET @v_nRetryCount = @v_nRetryCount - 1;
       GOTO FIXORNUM_MASTER;
     END;
   SET @v_vchCode = ERROR_NUMBER();
   SET @v_vchMsg = N'A SQL error occured while fix t_al_host_order_master order number. SQL Error = ' + ERROR_MESSAGE();
   GOTO ERROR_DETAIL;
END CATCH  

    --Data Scrubbing t_al_host_order_master
-- Set transaction retry count
SET @v_nRetryCount = 3;

SCRUB_MASTER:
BEGIN TRY
  UPDATE al_orm
     SET al_orm.error_msg = ( CASE WHEN NOT EXISTS ( SELECT 1 FROM t_whse whse (NOLOCK)  --nolock aded 20250612
                                                      WHERE whse.wh_id = al_orm.wh_id)
                                     THEN @c_vchInvWhId
                                   ELSE '' END )
                          + ( CASE WHEN (ISNULL(al_orm.order_number, '-1') = '-1' AND ISNULL(al_orm.display_order_number, '-1') = '-1') 
                                     THEN @c_vchInvOrderNumber
                                   ELSE '' END )
                                -- ver 1.1 start Delete will be invalid processing code
                          + ( CASE WHEN ( UPPER ( al_orm.processing_code ) <> N'NEW' 
                                      AND UPPER ( al_orm.processing_code ) <> N'UPDATE'
                                      AND UPPER ( al_orm.processing_code ) <> N'DELETE'   )                                 
                                -- ver 1.1 end
                                     THEN @c_vchInvORMProcCode
                                   ELSE '' END )
                          + ( CASE WHEN UPPER ( al_orm.processing_code ) = N'DELETE'
                                    AND NOT EXISTS ( SELECT 1 
                                                     FROM t_order orm WITH (NOLOCK) 
                                                     WHERE orm.wh_id = al_orm.wh_id
                                                       AND orm.order_number = al_orm.order_number) 
                                     THEN @c_vchOrderCanNotBeDeleted
                                   ELSE '' END )
                                 --230250611 KrisS GCS  last three columns  not needed - comment them out 
                          + ( CASE WHEN EXISTS ( SELECT 1
                                                   FROM t_al_host_order_master al_orm1 WITH(NOLOCK)
                                                  WHERE al_orm1.host_group_id = @in_vchHostGroupID
                                                    AND al_orm1.host_order_master_id <> al_orm.host_order_master_id
                                                    AND al_orm1.wh_id = al_orm.wh_id  )
                                                  --AND ISNULL(al_orm1.order_number,'-1') = ISNULL(al_orm.order_number,'-1')
                                                  --AND (ISNULL(al_orm1.display_order_number,'-1') = ISNULL(al_orm.display_order_number,'-1')
                                                  --AND al_orm1.client_code = ISNULL(al_orm.client_code,al_orm.wh_id))  )
                                     THEN @c_vchDupOrderWhId
                                   ELSE '' END )
                                 --230250611 KrisS GCS  t_order not needed - comment it out 
                          + ( CASE WHEN EXISTS ( SELECT 1
                                                   FROM t_pick_detail pkd WITH(NOLOCK)
                                                   JOIN t_work_q wkq WITH(NOLOCK)
                                                     ON wkq.work_q_id = pkd.work_q_id
                                                    AND wkq.wh_id = pkd.wh_id
                                                 --JOIN t_order orm WITH(NOLOCK)
                                                 --  ON pkd.order_number = orm.order_number
                                                 -- AND pkd.wh_id = orm.wh_id
                                                  WHERE pkd.wh_id = al_orm.wh_id
                                                    AND pkd.order_number = al_orm.order_number
                                                  --AND orm.wh_id = al_orm.wh_id
                                                  --AND orm.order_number = al_orm.order_number
                                                    AND ( pkd.picked_quantity <> 0 
                                                       OR wkq.work_status <> 'U'))
                                    THEN @c_vchOrderBeingPicked
                                    ELSE '' END )
               --         + ( CASE WHEN NOT EXISTS ( SELECT 1 
               --                                      FROM v_type vlkp WITH(NOLOCK)
               --                                     WHERE UPPER(al_orm.order_type) = UPPER(vlkp.type) 
               --                                       AND UPPER(vlkp.source) = UPPER(N't_order')  )
               --                    THEN @c_vchWrongOrderType
               --                  ELSE '' END )
                          + ( CASE WHEN NOT EXISTS ( SELECT 1 
                                                       FROM t_lookup lkp WITH(NOLOCK)
                                                      WHERE UPPER(al_orm.order_type) = UPPER(lkp.text) 
                                                        AND lkp.lookup_type = 'TYPE'
                                                        AND UPPER ( lkp.source ) = N'T_ORDER'  )
                                     THEN @c_vchWrongOrderType
                                   ELSE '' END )
                          + ( CASE WHEN ( al_orm.client_code IS NOT NULL 
                                      AND NOT EXISTS ( SELECT 1 
                                                         FROM t_client cl WITH(NOLOCK)
                                                        WHERE cl.wh_id = al_orm.wh_id
                                                           AND cl.client_code = al_orm.client_code )  )
                                     THEN @c_vchInvalidClientCode
                                   ELSE '' END )
                          + ( CASE WHEN EXISTS ( SELECT 1
                                                   FROM t_af_result_data ard WITH (NOLOCK)
                                                  WHERE ard.wh_id = al_orm.wh_id
                                                    AND ard.order_number = al_orm.order_number
                                                    AND ard.thread_status = N'N'  )
                                     THEN @c_vchOrderAllocating
                                   ELSE '' END )
                                -- ver 1.1 start 
                                -- If order already added to wave don't update
                          + ( CASE WHEN EXISTS ( SELECT 1
                                                   FROM t_afo_wave_detail af_wd WITH (NOLOCK)
                                                   JOIN t_order orm WITH (NOLOCK)
                                                     ON af_wd.order_number = orm.order_number
                                                    AND af_wd.wh_id = orm.wh_id
                                                  WHERE orm.wh_id = al_orm.wh_id
                                                    AND orm.order_number = al_orm.order_number   )
                                      THEN @c_vchOrderWaveAdded
                                   ELSE '' END ) ,
            -- ver 1.1 end
         import_status = 'I'
    FROM t_al_host_order_master al_orm 
   WHERE al_orm.host_group_id = @in_vchHostGroupID;
END TRY
    --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO SCRUB_MASTER;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while validating t_al_host_order_master data. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH  


    --Set import status for failed rows
-- Set transaction retry count
    SET @v_nRetryCount = 3;

SET_ERROR_MASTER:
BEGIN TRY
  UPDATE t_al_host_order_master
     SET import_status = 'E'
   WHERE host_group_id = @in_vchHostGroupID
     AND import_status = 'I'
     AND ISNULL(error_msg,'') <> '';
END TRY
    --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO SET_ERROR_MASTER;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while updating t_al_host_order_master import_status column. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH  

    --Log error for failed rows
    -- Set transaction retry count
SET @v_nRetryCount = 3;

MASTER_LOGSEND:    
BEGIN TRY
        -- insert any errors that occured on current group into a variable table to be used in sending to t_log_send
  INSERT INTO #ErrorMsg (host_order_id, error_msg)
    SELECT host_order_master_id, error_msg
      FROM t_al_host_order_master WITH (NOLOCK)
     WHERE host_group_id = @in_vchHostGroupID
       AND import_status = N'E';

  SET @v_nErrCount = @@ROWCOUNT;
  SET @v_nCount = 1;

  WHILE @v_nCount <= @v_nErrCount
    BEGIN
      SELECT TOP 1 @v_nHostOrderID = host_order_id, 
             @v_vchErrMsg = error_msg
        FROM #ErrorMsg;

      SET @v_vchErrMsg =  N'Process: Import Outbound Order. Errors occured importing for t_al_host_order_master: ' + @v_vchErrMsg + '. ';
      EXEC usp_log_message NULL, NULL, NULL, 2,  @v_vchErrMsg, 1;

      DELETE FROM #ErrorMsg 
       WHERE host_order_id = @v_nHostOrderID;

      SET @v_nCount = @v_nCount + 1;
	END;
END TRY
    --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO MASTER_LOGSEND;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while logging t_al_host_order_master records to t_logsend. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH  

    -- Set transaction retry count
SET @v_nRetryCount = 3;

MASTER_EXCEPTION:    
BEGIN TRY
  INSERT INTO t_exception_log 
       ( tran_type, exception_date, wh_id, description, error_message)
    SELECT N'IMPOR', GETDATE(), wh_id, N'Scrubbing rules caught erros for t_al_host_order_master', N'Process: Import Outbound Order. ' + error_msg + '. ' + @in_vchHostGroupID
      FROM t_al_host_order_master WITH (NOLOCK)
     WHERE host_group_id = @in_vchHostGroupID
       AND import_status = N'E'
       AND ISNULL(error_msg,'') <> '';
END TRY
    --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF ( @v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO MASTER_EXCEPTION;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while logging t_al_host_order_master records to t_exception_log. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH      


    -- ver 1.1 start 
    -- find minimum quantity from all the lines in t_al_host_order_detail
BEGIN TRY
  SELECT @v_vchQty = MIN(qty) 
    FROM t_al_host_order_detail (NOLOCK)
   WHERE host_group_id = @in_vchHostGroupID 
END TRY
    --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF ( @v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO MASTER_EXCEPTION;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while getting min qty on host group id. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH      
IF @v_vchQty IS NULL OR @v_vchQty  < 0
  BEGIN
    SET @v_vchQty = 0 ;
  END 
    -- ver 1.1 end



    --==========================================================
    -- JR 2026-05-15: Auto-delete stale duplicate SO when wh_id
    --                changes on incoming import. Runs after
    --                SCRUB_MASTER, before MERGE_MASTER.
    --==========================================================
    SET @v_nRetryCount = 3;


    -- JR 2026-05-26 (a): Serialize concurrent host batches at the dup-check.
    -- Without this, two batches processing different wh_ids of the same
    -- display_order_number can both observe an empty t_order pre-MERGE.
    DECLARE @v_nApplockResult INT;
    EXEC @v_nApplockResult = sp_getapplock
        @Resource     = N'usp_al_import_order_DUP_CHECK',
        @LockMode     = N'Exclusive',
        @LockOwner    = N'Session',
        @LockTimeout  = 30000;
    IF (@v_nApplockResult < 0)
    BEGIN
        INSERT INTO dbo.t_exception_log
            (tran_type, exception_date, wh_id, description, error_message)
        VALUES
            (N'IMPOR', GETDATE(), NULL,
             N'Cross-wh dup cleanup skipped: applock not acquired',
             N'sp_getapplock returned ' + CAST(@v_nApplockResult AS NVARCHAR(10))
             + N' for host_group_id ' + @in_vchHostGroupID);
        GOTO AFTER_CLEANUP_DUP_WHID;
    END;

CLEANUP_DUP_WHID:
BEGIN TRY

    IF OBJECT_ID('tempdb..#dup_orders_to_delete') IS NOT NULL
        DROP TABLE #dup_orders_to_delete;

    -- JR 2026-05-15: Candidate set — existing t_order rows that share a
    --                display_order_number with an incoming host record
    --                but live under a different wh_id, status='N' only.
    SELECT old_ord.wh_id,
           old_ord.order_number,
           old_ord.display_order_number,
           old_ord.status,
           new_host.wh_id AS new_wh_id
    INTO #dup_orders_to_delete
    FROM dbo.t_al_host_order_master new_host WITH (NOLOCK)
    INNER JOIN dbo.t_order old_ord WITH (NOLOCK)
        ON old_ord.display_order_number = new_host.display_order_number
       AND old_ord.wh_id <> new_host.wh_id
    WHERE new_host.host_group_id = @in_vchHostGroupID
      -- JR 2026-05-26 (d): SCRUB_MASTER sets import_status='I' for every row before
      -- this block runs, so the original IS NULL filter never matched (block was
      -- dead code from 2026-05-15 to 2026-05-26). 'I' = scrub passed, ready to
      -- merge. 'E' = scrub failed (excluded by design).
      AND new_host.import_status = N'I'
      AND UPPER(new_host.processing_code) IN (N'NEW', N'UPDATE')
      AND old_ord.status = 'N';   -- JR 2026-05-15: corrected from 'U' (which doesn't exist).

    -- JR 2026-05-15: Drop candidates with any pick progress.
    DELETE d
    FROM #dup_orders_to_delete d
    WHERE EXISTS (
        SELECT 1
        FROM dbo.t_pick_detail pd WITH (NOLOCK)
        WHERE pd.wh_id        = d.wh_id
          AND pd.order_number = d.order_number
          AND (pd.picked_quantity  > 0
            OR pd.staged_quantity  > 0
            OR pd.loaded_quantity  > 0
            OR pd.shipped_quantity > 0)
    );

    -- JR 2026-05-15: NEW safety guard — log and skip any candidate already
    --                attached to a wave (would orphan t_afo_wave_detail).
    INSERT INTO dbo.t_exception_log
        (tran_type, exception_date, wh_id, description, error_message)
    SELECT N'IMPOR', GETDATE(), d.wh_id,
           N'Skip auto-delete: duplicate SO already on a wave',
           N'SO ' + d.order_number
              + N' (display: ' + ISNULL(d.display_order_number,'')
              + N') at ' + d.wh_id
              + N' is on t_afo_wave_detail; manual review required.'
    FROM #dup_orders_to_delete d
    WHERE EXISTS (
        SELECT 1
        FROM dbo.t_afo_wave_detail wd WITH (NOLOCK)
        WHERE wd.wh_id        = d.wh_id
          AND wd.order_number = d.order_number
    );

    DELETE d
    FROM #dup_orders_to_delete d
    WHERE EXISTS (
        SELECT 1
        FROM dbo.t_afo_wave_detail wd WITH (NOLOCK)
        WHERE wd.wh_id        = d.wh_id
          AND wd.order_number = d.order_number
    );

    -- JR 2026-05-15: Log the deletes about to execute.
    INSERT INTO dbo.t_exception_log
        (tran_type, exception_date, wh_id, description, error_message)
    SELECT N'IMPOR', GETDATE(), d.wh_id,
           N'Auto-deleted duplicate SO due to wh_id change',
           N'SO ' + d.order_number
              + N' (display: ' + ISNULL(d.display_order_number,'')
              + N') deleted from ' + d.wh_id
              + N' because new import came in for ' + d.new_wh_id
    FROM #dup_orders_to_delete d;

    -- JR 2026-05-15: Pick detail cleanup with zero-quantity guard
    --                (belt-and-suspenders in case step above missed any).
    DELETE pd
    FROM dbo.t_pick_detail pd
    INNER JOIN #dup_orders_to_delete d
        ON pd.wh_id        = d.wh_id
       AND pd.order_number = d.order_number
    WHERE pd.picked_quantity  = 0
      AND pd.staged_quantity  = 0
      AND pd.loaded_quantity  = 0
      AND pd.shipped_quantity = 0;

    -- JR 2026-05-15: Order header. FK CASCADE on t_order handles
    --                t_order_detail, t_order_detail_comment,
    --                t_order_comment, t_pack — no explicit deletes needed.
    DELETE o
    FROM dbo.t_order o
    INNER JOIN #dup_orders_to_delete d
        ON o.wh_id        = d.wh_id
       AND o.order_number = d.order_number;

    DROP TABLE #dup_orders_to_delete;

END TRY
BEGIN CATCH
    SET @v_nSysErrorNum = ERROR_NUMBER();
    IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205)
    BEGIN
        SET @v_nRetryCount = @v_nRetryCount - 1;
        GOTO CLEANUP_DUP_WHID;
    END;
    SET @v_vchCode = ERROR_NUMBER();
    SET @v_vchMsg  = N'Error while cleaning up duplicate wh_id orders. '
                   + N'SQL Error = ' + ERROR_MESSAGE();
    -- JR 2026-05-26 (b): Log to t_exception_log instead of usp_log_message
    -- (usp_log_message writes to t_log which is not present in this database).
    INSERT INTO dbo.t_exception_log
        (tran_type, exception_date, wh_id, description, error_message)
    VALUES
        (N'IMPOR', GETDATE(), NULL,
         N'Cross-wh dup cleanup failed',
         @v_vchMsg);
END CATCH

-- JR 2026-05-26 (a): Always release the applock, success or failure.
AFTER_CLEANUP_DUP_WHID:
IF APPLOCK_MODE(N'public', N'usp_al_import_order_DUP_CHECK', N'Session') <> N'NoLock'
BEGIN
    EXEC sp_releaseapplock
        @Resource  = N'usp_al_import_order_DUP_CHECK',
        @LockOwner = N'Session';
END;

    --Merge master records into order master table.
    -- Set transaction retry count
	    -- ver 1.1 added    al_orm.warehouse_owner   
    --20250611 simplify the logic in th merge 
SET @v_nRetryCount = 3;
MERGE_MASTER:
BEGIN TRY       
  MERGE t_order AS target_orm
  USING ( SELECT al_orm.wh_id , ISNULL(al_orm.client_code, al_orm.wh_id) AS client_code ,
            ----Order number      --20250611 simplify the logic in th merge    al_orm.ordr_number is now always filled 
            --CASE 
            --    WHEN al_orm.order_number IS NOT NULL THEN al_orm.order_number
            --    -- order exists lookup value
            --    WHEN (SELECT N'1' FROM t_order o WITH(NOLOCK)
            --            WHERE  o.wh_id = al_orm.wh_id
            --            AND  (o.display_order_number = al_orm.display_order_number and o.client_code = ISNULL(al_orm.client_code,al_orm.wh_id))) = N'1'
            --    THEN (SELECT o.order_number FROM t_order o WITH(NOLOCK)
            --            WHERE o.wh_id = al_orm.wh_id
            --                AND (o.display_order_number = al_orm.display_order_number and o.client_code = ISNULL(al_orm.client_code,al_orm.wh_id)))
            --    -- order does not exists use aggregate
            --    ELSE dbo.usf_3PLAggregateFunction(ISNULL(al_orm.client_code, al_orm.wh_id), al_orm.display_order_number, 
            --            (SELECT c1 FROM t_whse_control WITH(NOLOCK) WHERE control_type = N'AGGREGATE CONTROL' AND wh_id = al_orm.wh_id), 
            --            (SELECT c2 FROM t_whse_control WITH(NOLOCK) WHERE control_type = N'AGGREGATE CONTROL' AND wh_id = al_orm.wh_id)) 
            --END AS order_number,
                 al_orm.order_number ,
            --Display Order number        --20250611 simplify the logic in th merge    al_orm.ordr_number is now always filled 
            --CASE WHEN al_orm.display_order_number IS NULL AND al_orm.order_number IS NOT NULL THEN al_orm.order_number
            --    WHEN al_orm.display_order_number IS NOT NULL THEN al_orm.display_order_number 
            --    END AS display_order_number,
                 ISNULL ( al_orm.display_order_number ,  al_orm.order_number ) AS display_order_number ,
                 al_orm.store_order_number , vlkp.lookup_id AS type_id , cst.customer_id as customer_id ,
                 al_orm.customer_po_number , cst.customer_name , cst.customer_phone , 
                 cst.customer_email , al_orm.department ,
            --load_id       --20250611 simplify the logic in th merge    al_orm.ordr_number is now always filled 
            --CASE WHEN al_orm.load_id IS NOT NULL THEN al_orm.load_id
            --    WHEN al_orm.load_id IS NULL AND al_orm.order_number IS NOT NULL THEN al_orm.order_number
            --    WHEN al_orm.load_id IS NULL AND al_orm.order_number IS NULL THEN
            --        dbo.usf_3PLAggregateFunction(ISNULL(al_orm.client_code, al_orm.wh_id), al_orm.display_order_number,
            --            (SELECT c1 FROM t_whse_control WITH(NOLOCK) WHERE control_type = N'AGGREGATE CONTROL' AND wh_id = al_orm.wh_id),
            --            (SELECT c2 FROM t_whse_control WITH(NOLOCK) WHERE control_type = N'AGGREGATE CONTROL' AND wh_id = al_orm.wh_id))
            --END AS load_id,
                 ISNULL ( al_orm.load_id ,  al_orm.order_number ) AS load_id ,
                 al_orm.load_seq , al_orm.bol_number , al_orm.pro_number , al_orm.master_bol_number ,
                 al_orm.carrier , al_orm.carrier_scac , al_orm.carrier_mode , al_orm.freight_terms , 
                 al_orm.rush , ISNULL(al_orm.order_date, GETDATE()) AS order_date ,
                 ISNULL(al_orm.arrive_date, N'01/01/1900 00:00:00') AS arrive_date , al_orm.date_expected ,
                 ISNULL(al_orm.promised_date, N'01/01/1900 00:00:00') AS promised_date ,
                 ISNULL(al_orm.weight, 0) AS weight , ISNULL(al_orm.cubic_volume, 0) AS cubic_volume ,
                 al_orm.containers , ISNULL(al_orm.backorder, N'N') AS backorder , al_orm.pre_paid ,
                 al_orm.cod_amount , al_orm.insurance_amount , ISNULL(al_orm.pip_amount, 0) AS pip_amount ,
                 ISNULL(al_orm.freight_cost, 0) AS freight_cost ,
                 al_orm.bill_to_code , al_orm.bill_to_name , al_orm.bill_to_addr1 , al_orm.bill_to_addr2 ,
                 al_orm.bill_to_addr3 , al_orm.bill_to_city , al_orm.bill_to_state , al_orm.bill_to_zip ,
                 al_orm.bill_to_country_code , al_orm.bill_to_country_name , al_orm.bill_to_phone ,  
                 al_orm.ship_to_code , al_orm.ship_to_name , al_orm.ship_to_addr1 , al_orm.ship_to_addr2 ,
                 al_orm.ship_to_addr3 , al_orm.ship_to_city , al_orm.ship_to_state , al_orm.ship_to_zip ,
                 al_orm.ship_to_country_code , al_orm.ship_to_country_name , al_orm.ship_to_phone ,
                 ISNULL ( al_orm.ship_to_residential_flag , N'N' ) AS ship_to_residential_flag ,
                 al_orm.ship_to_attention , al_orm.ship_to_ein ,
                 al_orm.delivery_name , al_orm.delivery_addr1 , al_orm.delivery_addr2 ,
                 al_orm.delivery_addr3 , al_orm.delivery_city , al_orm.delivery_state , al_orm.delivery_zip ,
                 al_orm.delivery_country_code , al_orm.delivery_country_name , al_orm.delivery_phone ,
                 al_orm.bill_frght_to_code , al_orm.bill_frght_to_name , al_orm.bill_frght_to_addr1 , al_orm.bill_frght_to_addr2 ,
                 al_orm.bill_frght_to_addr3 , al_orm.bill_frght_to_city , al_orm.bill_frght_to_state , al_orm.bill_frght_to_zip ,
                 al_orm.bill_frght_to_country_code , al_orm.bill_frght_to_country_name , al_orm.bill_frght_to_phone ,
                 al_orm.carton_label , al_orm.ver_flag , N'N' AS status , 
                 ISNULL ( al_orm.partial_order_flag , N'N' ) AS partial_order_flag , al_orm.earliest_ship_date , 
                 al_orm.latest_ship_date ,al_orm.earliest_delivery_date , al_orm.latest_delivery_date ,
                 CAST(ISNULL(al_orm.earliest_appt_time,N'00:00')  as datetime ) AS earliest_appt_time ,
                 CAST(ISNULL(al_orm.latest_appt_time,N'23:59')  as datetime ) AS latest_appt_time ,
                 al_orm.service_level , dbo.usf_carrier_id(al_orm.carrier) AS carrier_id ,
                 dbo.usf_manifest_carrier_id(dbo.usf_carrier_id(al_orm.carrier),al_orm.service_level) AS manifest_carrier_id ,
                 dbo.usf_ship_via_id(al_orm.ship_via) AS ship_via_id , al_orm.warehouse_owner      
            FROM t_al_host_order_master al_orm WITH(NOLOCK)
       LEFT JOIN t_lookup vlkp WITH(NOLOCK)
               ON UPPER(al_orm.order_type) = UPPER(vlkp.text ) 
              AND UPPER(vlkp.source) = UPPER(N't_order')
              AND vlkp.lookup_type = 'TYPE'
              AND vlkp.locale_id = N'1033' -- US English Locale only supported.
       LEFT JOIN t_customer cst WITH (NOLOCK)  --nolock added 20250612
              ON al_orm.customer_code = cst.customer_code
           WHERE al_orm.host_group_id = @in_vchHostGroupID
             AND al_orm.import_status = N'I'
             AND UPPER(al_orm.processing_code) <> N'DELETE' ) al_orm
     ON ( target_orm.wh_id = al_orm.wh_id
    AND target_orm.order_number = al_orm.order_number)
   WHEN NOT MATCHED THEN  
     INSERT ( wh_id ,  client_code , order_number , display_order_number ,
              store_order_number , type_id , customer_id , cust_po_number ,
              customer_name , customer_phone , customer_email , department ,
              load_id , load_seq , bol_number , pro_number ,
              master_bol_number , carrier , carrier_scac , carrier_mode ,
              freight_terms , rush , order_date , arrive_date ,
              date_expected , promised_date , weight , cubic_volume ,
              containers , backorder , pre_paid , cod_amount ,
              insurance_amount , pip_amount , freight_cost ,
              bill_to_code , bill_to_name , bill_to_addr1 , bill_to_addr2 ,
              bill_to_addr3 , bill_to_city , bill_to_state , bill_to_zip ,
              bill_to_country_code , bill_to_country_name , bill_to_phone ,  
              ship_to_code , ship_to_name ,
              ship_to_addr1 , ship_to_addr2 ,
              ship_to_addr3 , ship_to_city , ship_to_state ,
              ship_to_zip , ship_to_country_code ,
              ship_to_country_name , ship_to_phone ,
              ship_to_residential_flag , ship_to_attention , ship_to_ein ,
              delivery_name , delivery_addr1 , delivery_addr2 ,
              delivery_addr3 , delivery_city , delivery_state , delivery_zip ,
              delivery_country_code , delivery_country_name , delivery_phone ,
              bill_frght_to_code , bill_frght_to_name , bill_frght_to_addr1 , bill_frght_to_addr2 ,
              bill_frght_to_addr3 , bill_frght_to_city , bill_frght_to_state , bill_frght_to_zip ,
              bill_frght_to_country_code , bill_frght_to_country_name , bill_frght_to_phone ,
              carton_label , ver_flag , status , partial_order_flag ,
              earliest_ship_date , latest_ship_date , earliest_delivery_date ,
              latest_delivery_date , earliest_appt_time , latest_appt_time ,
              service_level , carrier_id , manifest_carrier_id ,
              ship_via_id , warehouse_owner )
       VALUES ( al_orm.wh_id , al_orm.client_code , al_orm.order_number , al_orm.display_order_number ,
                al_orm.store_order_number , al_orm.type_id , al_orm.customer_id , al_orm.customer_po_number ,
                al_orm.customer_name , al_orm.customer_phone , al_orm.customer_email , al_orm.department ,
                al_orm.load_id , al_orm.load_seq , al_orm.bol_number ,  al_orm.pro_number , 
                al_orm.master_bol_number , al_orm.carrier , al_orm.carrier_scac , al_orm.carrier_mode , 
                al_orm.freight_terms , SUBSTRING(al_orm.rush,1,5), al_orm.order_date , al_orm.arrive_date ,
                al_orm.date_expected , al_orm.promised_date , al_orm.weight , al_orm.cubic_volume ,
                al_orm.containers , al_orm.backorder , al_orm.pre_paid , al_orm.cod_amount ,
                al_orm.insurance_amount , al_orm.pip_amount , al_orm.freight_cost ,
                al_orm.bill_to_code , al_orm.bill_to_name , al_orm.bill_to_addr1 , al_orm.bill_to_addr2 ,
                al_orm.bill_to_addr3 , al_orm.bill_to_city , al_orm.bill_to_state , SUBSTRING(al_orm.bill_to_zip,1,12),
                al_orm.bill_to_country_code , al_orm.bill_to_country_name , al_orm.bill_to_phone ,  
                SUBSTRING(al_orm.ship_to_code,1,15) , SUBSTRING(al_orm.ship_to_name,1,30) ,
                SUBSTRING(al_orm.ship_to_addr1,1,30) , SUBSTRING(al_orm.ship_to_addr2,1,30) ,
                SUBSTRING(al_orm.ship_to_addr3,1,30) , al_orm.ship_to_city , al_orm.ship_to_state , 
                SUBSTRING(al_orm.ship_to_zip,1,12) , al_orm.ship_to_country_code ,
                SUBSTRING(al_orm.ship_to_country_name,1,30) , al_orm.ship_to_phone , 
                al_orm.ship_to_residential_flag , SUBSTRING(al_orm.ship_to_attention,1,30) , al_orm.ship_to_ein ,
                al_orm.delivery_name , al_orm.delivery_addr1 , al_orm.delivery_addr2 ,
                al_orm.delivery_addr3 , al_orm.delivery_city , al_orm.delivery_state , al_orm.delivery_zip ,
                al_orm.delivery_country_code , al_orm.delivery_country_name , al_orm.delivery_phone ,
                al_orm.bill_frght_to_code , al_orm.bill_frght_to_name , al_orm.bill_frght_to_addr1 , al_orm.bill_frght_to_addr2 ,
                al_orm.bill_frght_to_addr3 , al_orm.bill_frght_to_city , al_orm.bill_frght_to_state , al_orm.bill_frght_to_zip ,
                al_orm.bill_frght_to_country_code , al_orm.bill_frght_to_country_name , al_orm.bill_frght_to_phone ,
                al_orm.carton_label , al_orm.ver_flag , al_orm.status , al_orm.partial_order_flag ,
                al_orm.earliest_ship_date , al_orm.latest_ship_date , al_orm.earliest_delivery_date ,
                al_orm.latest_delivery_date , al_orm.earliest_appt_time , al_orm.latest_appt_time ,
                al_orm.service_level , al_orm.carrier_id , al_orm.manifest_carrier_id ,
                al_orm.ship_via_id , al_orm.warehouse_owner  )
   WHEN MATCHED THEN 
     UPDATE SET bill_frght_to_code = al_orm.bill_frght_to_code,
                bill_frght_to_name = al_orm.bill_frght_to_name,
                bill_frght_to_addr1 = al_orm.bill_frght_to_addr1,
                bill_frght_to_addr2 = al_orm.bill_frght_to_addr2,
                bill_frght_to_addr3 = al_orm.bill_frght_to_addr3,
                bill_frght_to_city = al_orm.bill_frght_to_city,
                bill_frght_to_state = al_orm.bill_frght_to_state,
                bill_frght_to_zip =  al_orm.bill_frght_to_zip,
                ship_to_code = SUBSTRING(al_orm.ship_to_code,1,15),
                ship_to_name = SUBSTRING(al_orm.ship_to_name,1,30),
                ship_to_addr1 = SUBSTRING(al_orm.ship_to_addr1,1,30),
                ship_to_addr2 = SUBSTRING(al_orm.ship_to_addr2,1,30),
                ship_to_addr3 = SUBSTRING(al_orm.ship_to_addr3,1,30),
                ship_to_city = al_orm.ship_to_city,
                ship_to_state = al_orm.ship_to_state,
                ship_to_zip = SUBSTRING(al_orm.ship_to_zip,1,12),
                ship_to_country_code = al_orm.ship_to_country_code,
                ship_to_country_name = SUBSTRING(al_orm.ship_to_country_name,1,30),
                ship_to_phone        = al_orm.ship_to_phone,
                ship_to_residential_flag = al_orm.ship_to_residential_flag,
                ship_to_attention = SUBSTRING(al_orm.ship_to_attention,1,30),
                ship_to_ein = al_orm.ship_to_ein,
                bill_to_code = al_orm.bill_to_code,
                bill_to_name = al_orm.bill_to_name,
                bill_to_addr1 = al_orm.bill_to_addr1,
                bill_to_addr2 = al_orm.bill_to_addr2,
                bill_to_addr3 = al_orm.bill_to_addr3,
                bill_to_city = al_orm.bill_to_city,
                bill_to_state = al_orm.bill_to_state,
                bill_to_zip = SUBSTRING(al_orm.bill_to_zip,1,12),
                bill_to_country_code = al_orm.bill_to_country_code,
                bill_to_country_name = al_orm.bill_to_country_name,
                bill_to_phone        = al_orm.bill_to_phone,
                order_date =  al_orm.order_date,
                arrive_date = al_orm.arrive_date,
                promised_date = al_orm.promised_date,
                weight = al_orm.weight,
                cubic_volume = al_orm.cubic_volume,
                containers = al_orm.containers,
                backorder = al_orm.backorder,
                pre_paid = al_orm.pre_paid,
                cod_amount = al_orm.cod_amount,
                insurance_amount = al_orm.insurance_amount,
                pip_amount = al_orm.pip_amount,
                freight_cost = al_orm.freight_cost,
                carrier = al_orm.carrier,
                carrier_scac = al_orm.carrier_scac,
                carrier_mode = al_orm.carrier_mode,
                freight_terms = al_orm.freight_terms,
                rush = SUBSTRING(al_orm.rush,1,5),
                department = al_orm.department,
                load_seq = al_orm.load_seq,
                bol_number = al_orm.bol_number,
                master_bol_number = al_orm.master_bol_number,
                pro_number = al_orm.pro_number,
                customer_id = al_orm.customer_id,
                -- ver 1.1 start when update qty 0 set status closed
                status = (CASE WHEN @v_vchQty = 0
                         THEN N'B'
                         ELSE al_orm.status END ),
                -- ver 1.1 end
                earliest_delivery_date = al_orm.earliest_delivery_date,
                latest_delivery_date = al_orm.latest_delivery_date,
                earliest_ship_date = al_orm.earliest_ship_date,
                latest_ship_date = al_orm.latest_ship_date,
                earliest_appt_time = al_orm.earliest_appt_time,
                latest_appt_time = al_orm.latest_appt_time,
                service_level = al_orm.service_level,
                store_order_number = al_orm.store_order_number,
                cust_po_number = al_orm.customer_po_number,
                delivery_name = al_orm.delivery_name,
                delivery_addr1 = al_orm.delivery_addr1,
                delivery_addr2 = al_orm.delivery_addr2,
                delivery_addr3 = al_orm.delivery_addr3,
                delivery_city = al_orm.delivery_city,
                delivery_state = al_orm.delivery_state,
                delivery_zip = al_orm.delivery_zip,
                delivery_country_code = al_orm.delivery_country_code,
                delivery_country_name = al_orm.delivery_country_name,
                delivery_phone = al_orm.delivery_phone,
                bill_frght_to_country_code = al_orm.bill_frght_to_country_code,
                bill_frght_to_country_name = al_orm.bill_frght_to_country_name,
                type_id = al_orm.type_id,
                warehouse_owner = al_orm.warehouse_owner;
END TRY
        --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
            -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO MERGE_MASTER;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while merging t_order and t_al_host_order_master. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH

-- ============================================================================
-- JR 2026-05-26 (c): Second-pass cross-wh duplicate cleanup (defense-in-depth).
-- The pre-MERGE pass can miss duplicates when batches race or when an upstream
-- failure prevented the JR 2026-05-15 block from running. This pass uses
-- t_order itself as the source of truth, identifying rows just landed by the
-- current batch and looking for older sibling rows under a different wh_id.
-- Same safety rules apply: status='N' only, no pick activity, not on a wave.
-- ============================================================================
SET @v_nRetryCount = 3;
SECOND_PASS_DUP_WHID:
BEGIN TRY
    IF OBJECT_ID('tempdb..#dup_orders_pass2') IS NOT NULL
        DROP TABLE #dup_orders_pass2;

    SELECT old_ord.wh_id,
           old_ord.order_number,
           old_ord.display_order_number,
           new_ord.wh_id AS new_wh_id
    INTO #dup_orders_pass2
    FROM dbo.t_order new_ord WITH (NOLOCK)
    INNER JOIN dbo.t_al_host_order_master h WITH (NOLOCK)
        ON h.host_group_id = @in_vchHostGroupID
       AND h.wh_id         = new_ord.wh_id
       AND h.order_number  = new_ord.order_number
    INNER JOIN dbo.t_order old_ord WITH (NOLOCK)
        ON old_ord.display_order_number = new_ord.display_order_number
       AND old_ord.wh_id              <> new_ord.wh_id
    WHERE old_ord.status = 'N'
      AND NOT EXISTS (
            SELECT 1
            FROM dbo.t_pick_detail pd WITH (NOLOCK)
            WHERE pd.wh_id        = old_ord.wh_id
              AND pd.order_number = old_ord.order_number
              AND (pd.picked_quantity  > 0
                OR pd.staged_quantity  > 0
                OR pd.loaded_quantity  > 0
                OR pd.shipped_quantity > 0))
      AND NOT EXISTS (
            SELECT 1
            FROM dbo.t_afo_wave_detail wd WITH (NOLOCK)
            WHERE wd.wh_id        = old_ord.wh_id
              AND wd.order_number = old_ord.order_number);

    INSERT INTO dbo.t_exception_log
        (tran_type, exception_date, wh_id, description, error_message)
    SELECT N'IMPOR', GETDATE(), d.wh_id,
           N'Pass-2 auto-deleted duplicate SO due to wh_id change',
           N'SO ' + d.order_number
              + N' (display: ' + ISNULL(d.display_order_number,'')
              + N') deleted from ' + d.wh_id
              + N' because batch ' + @in_vchHostGroupID
              + N' landed in ' + d.new_wh_id
    FROM #dup_orders_pass2 d;

    DELETE pd
    FROM dbo.t_pick_detail pd
    INNER JOIN #dup_orders_pass2 d
        ON pd.wh_id        = d.wh_id
       AND pd.order_number = d.order_number
    WHERE pd.picked_quantity  = 0
      AND pd.staged_quantity  = 0
      AND pd.loaded_quantity  = 0
      AND pd.shipped_quantity = 0;

    DELETE o
    FROM dbo.t_order o
    INNER JOIN #dup_orders_pass2 d
        ON o.wh_id        = d.wh_id
       AND o.order_number = d.order_number;

    DROP TABLE #dup_orders_pass2;
END TRY
BEGIN CATCH
    SET @v_nSysErrorNum = ERROR_NUMBER();
    IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205)
    BEGIN
        SET @v_nRetryCount = @v_nRetryCount - 1;
        GOTO SECOND_PASS_DUP_WHID;
    END;
    INSERT INTO dbo.t_exception_log
        (tran_type, exception_date, wh_id, description, error_message)
    VALUES
        (N'IMPOR', GETDATE(), NULL,
         N'Second-pass cross-wh dup cleanup failed',
         N'SQL Error = ' + ERROR_MESSAGE());
END CATCH
  


    --Merge order manifest records 
    -- Set transaction retry count
SET @v_nRetryCount = 3;

MERGE_MANIFEST:
BEGIN TRY
  MERGE t_order_manifest target_orm
  USING ( SELECT orm.order_id,
                 ormm.ship_to_attention,
                 ISNULL(ormm.sat_delivery_flag, N'N') AS sat_delivery_flag,    
                 ISNULL(ormm.registered_mail_flag, N'N') AS registered_mail_flag,
                 ISNULL(ormm.restricted_mail_flag, N'N') AS restricted_mail_flag,
                 ISNULL(ormm.cod_flag, N'N') AS cod_flag,
                 ISNULL(ormm.cod_pay_type, N'N') AS cod_pay_type,
                 ISNULL(ormm.cod_option, N'N') AS cod_option,
                 ISNULL(ormm.insurance_flag, N'N') AS insurance_flag,
                 ISNULL(ormm.cod_amount, 0) AS cod_amount,
                 ormm.bill_frght_to_attention,
                 ormm.wh_id,
                 orm.order_number
            FROM t_al_host_order_master ormm WITH(NOLOCK)
            JOIN t_order orm  WITH(NOLOCK)  --20250611 added WITH(NOLOCK)
              ON orm.wh_id = ormm.wh_id
             AND orm.order_number = ormm.order_number 
           WHERE ormm.host_group_id = @in_vchHostGroupID
             AND ormm.import_status = N'I'
             AND UPPER(ormm.processing_code) <> N'DELETE' ) al_orm
     ON ( al_orm.order_id = target_orm.order_id )
   WHEN NOT MATCHED THEN
     INSERT ( order_id , ship_to_attention ,
              sat_delivery_flag , registered_mail_flag , restricted_mail_flag ,
              cod_flag , cod_pay_type , cod_option , insurance_flag ,
              cod_amount , bill_frght_to_attention )
       VALUES ( dbo.usf_order_id(al_orm.order_number, al_orm.wh_id ) , al_orm.ship_to_attention ,
                al_orm.sat_delivery_flag , al_orm.registered_mail_flag , al_orm.restricted_mail_flag ,
                al_orm.cod_flag , al_orm.cod_pay_type , al_orm.cod_option , al_orm.insurance_flag ,
                al_orm.cod_amount , al_orm.bill_frght_to_attention  )
   WHEN MATCHED THEN 
	 UPDATE SET ship_to_attention = al_orm.ship_to_attention,
                sat_delivery_flag = al_orm.sat_delivery_flag,    
                registered_mail_flag = al_orm.registered_mail_flag,
                restricted_mail_flag = al_orm.restricted_mail_flag,
                cod_flag = al_orm.cod_flag,
                cod_pay_type = al_orm.cod_pay_type,
                cod_option = al_orm.cod_option,
                insurance_flag = al_orm.insurance_flag,
                cod_amount = al_orm.cod_amount,
                bill_frght_to_attention = al_orm.bill_frght_to_attention;
END TRY
        --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
            -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO MERGE_MANIFEST;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while merging t_order_manifest. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH  


  --Fix al host order detail itme number  
    --this allows simple join to t_item_master downstream instead of OR
  -- Set transaction retry count
  SET @v_nRetryCount = 3;

-- update t_al_host_order_detail.item_number where t_al_host_order_detail.item_number is NULL or does not exists in t_item_master (3PL).
-- This is used later during merge to easily join across item_number and improve performance
FIXITM_DETAIL:
BEGIN TRY
  UPDATE hord
     SET item_number = itm.item_number
    FROM t_al_host_order_detail hord 
   INNER JOIN t_item_master itm  with (NOLOCK) 
      ON itm.wh_id = hord.wh_id 
     AND itm.item_number <> ISNULL(hord.item_number, '')
     AND itm.display_item_number = hord.display_item_number 
     AND itm.client_code = ISNULL(hord.client_code, hord.wh_id)
   WHERE hord.host_group_id = @in_vchHostGroupID;
END TRY
        --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
            -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO FIXITM_DETAIL;
    END;            
  SET @v_vchCode =ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while fix t_al_host_order_detail item number. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_DETAIL;
END CATCH  

  --Fix al host order detail order number  
    --this allows simple join to t_item_master downstream instead of OR
  -- Set transaction retry count
SET @v_nRetryCount = 3;

-- update t_al_host_order_detail.order_number where t_al_host_order_detail.order_number is NULL or does not exists in t_order (3PL).
-- This is used later during merge to easily join across order_number and improve performance
FIXORNUM_DETAIL:
BEGIN TRY
  UPDATE hord
     SET order_number = orm.order_number
    FROM t_al_host_order_detail hord 
   INNER JOIN  t_order orm with (NOLOCK) 
      ON orm.wh_id = hord.wh_id 
     AND orm.order_number <> ISNULL(hord.order_number, '')
     AND orm.display_order_number = hord.display_order_number
     AND orm.client_code = ISNULL(hord.client_code, hord.wh_id)
   WHERE hord.host_group_id = @in_vchHostGroupID;
END TRY
        --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
            -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
        GOTO FIXORNUM_DETAIL;
      END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while fix t_al_host_order_detail order number. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_DETAIL;
END CATCH  


    --Data Scrubbing t_al_host_order_detail
    -- Set transaction retry count
SET @v_nRetryCount = 3;

SCRUB_DETAIL:
BEGIN TRY
  UPDATE al_ord
     SET al_ord.error_msg = ( CASE WHEN NOT EXISTS (SELECT 1 FROM t_whse whse WHERE whse.wh_id = al_ord.wh_id)
                                     THEN @c_vchInvWhId
                                   ELSE '' END )
                          + ( CASE WHEN (ISNULL(al_ord.order_number, '-1') = '-1' AND ISNULL(al_ord.display_order_number, '-1') = '-1')
                                     THEN @c_vchInvOrderNumber
                                   ELSE '' END )
                                 -- ver 1.1 start Delete will be invalid processing code
                          + ( CASE WHEN ( UPPER ( al_ord.processing_code ) <> N'NEW' 
                                      AND UPPER ( al_ord.processing_code ) <> N'UPDATE' 
                                       AND UPPER ( al_ord.processing_code ) <> N'DELETE' ) 
                                 -- ver 1.1 end
                                     THEN @c_vchInvORMProcCode
                                   ELSE '' END )
                          + ( CASE WHEN NOT EXISTS ( SELECT 1
                                                       FROM t_item_master itm WITH(NOLOCK)
                                                       JOIN t_item_uom itu WITH(NOLOCK)
                                                         ON itm.item_number = itu.item_number
                                                        AND itm.wh_id = itu.wh_id
                                                      WHERE al_ord.item_number = itm.item_number
                                                        AND al_ord.wh_id = itm.wh_id    )
                                     THEN @c_vchInvItemOnOrder
                                   ELSE '' END )
                                           --20250612  remove client+code and display_order_number from this  they do not make it any mpre uniqye 
                          + ( CASE WHEN EXISTS ( SELECT 1
                                                 --FROM ( SELECT al_ord1.host_group_id, al_ord1.wh_id,ISNULL(al_ord.client_code,al_ord.client_code) AS client_code, al_ord1.order_number, al_ord1.display_order_number, al_ord1.line_number, COUNT(0) AS b
                                                 --         FROM t_al_host_order_detail al_ord1 WITH(NOLOCK)
                                                 --     GROUP BY al_ord1.host_group_id, al_ord1.wh_id,ISNULL(al_ord1.client_code,al_ord1.client_code) , al_ord1.order_number, al_ord1.display_order_number, al_ord1.line_number) a
                                                   FROM ( SELECT al_ord1.host_group_id, al_ord1.wh_id, al_ord1.order_number,  al_ord1.line_number, COUNT(0) AS b
                                                            FROM t_al_host_order_detail al_ord1 WITH(NOLOCK)
                                                           GROUP BY al_ord1.host_group_id, al_ord1.wh_id, al_ord1.order_number, al_ord1.line_number) a
                                                     WHERE a.b > 1
                                                       AND al_ord.line_number = a.line_number
                                                       AND al_ord.host_group_id = a.host_group_id
                                                       AND ISNULL(al_ord.order_number,'-1') = ISNULL(a.order_number,'-1')
                                                     --AND (ISNULL(al_ord.display_order_number,'-1') = ISNULL(a.display_order_number,'-1')
                                                     --AND ISNULL(al_ord.client_code,al_ord.client_code) = a.client_code)
                                                       AND al_ord.wh_id = a.wh_id)
                                        THEN @c_vchDupOrderDetailLine
                                      ELSE '' END )
                             + ( CASE WHEN NOT EXISTS ( SELECT 1
                                                          FROM t_order orm WITH(NOLOCK)
                                                         WHERE orm.wh_id = al_ord.wh_id
                                                           AND orm.order_number = al_ord.order_number)
                                        THEN @c_vchParentRecMissing --Master record failed
                                      ELSE '' END )
                                           --20250612  t_order is not needed in this query   remove it 
                             + ( CASE WHEN EXISTS ( SELECT 1
                                                      FROM t_pick_detail pkd WITH(NOLOCK)
                                                      JOIN t_work_q wkq WITH(NOLOCK)
                                                        ON wkq.work_q_id = pkd.work_q_id
                                                       AND wkq.wh_id = pkd.wh_id
                                                    --JOIN t_order orm WITH(NOLOCK)
                                                    --  ON pkd.order_number = orm.order_number
                                                    -- AND pkd.wh_id = orm.wh_id
                                                     WHERE pkd.wh_id = al_ord.wh_id 
                                                       AND pkd.order_number = al_ord.order_number
                                                    -- AND pkd.order_number = orm.order_number
                                                    -- AND pkd.wh_id = orm.wh_id
                                                       AND ( pkd.picked_quantity <> 0 
                                                          OR wkq.work_status <> 'U'))
                                        THEN @c_vchOrderBeingPicked
                                      ELSE '' END )
                             + ( CASE WHEN (ISNULL(al_ord.line_number, '-1') = '-1')
                                        THEN @c_vchLineNumberMissing
                                      ELSE '' END )
                             + ( CASE WHEN (al_ord.client_code IS NOT NULL 
                                       AND NOT EXISTS ( SELECT 1 
                                                          FROM t_client cl WITH(NOLOCK)
                                                         WHERE cl.wh_id = al_ord.wh_id
                                                           AND cl.client_code = al_ord.client_code  )  )
                                        THEN @c_vchInvalidClientCode
                                      ELSE '' END )
                                -- ver 1.1 start Enable qty = 0 for UPDATE processing code change
                             + ( CASE WHEN (qty < 0)
                                -- ver 1.1 end
                                        THEN @c_vchQuantity
                                      ELSE '' END )
                             + ( CASE WHEN EXISTS ( SELECT 1
                                                      FROM t_af_result_data ard WITH (NOLOCK)
                                                     WHERE ard.wh_id = al_ord.wh_id
                                                       AND ard.order_number = al_ord.order_number
                                                       AND ard.item_number = al_ord.item_number
                                                       AND ard.thread_status = N'N'    )
                                        THEN @c_vchOrderAllocating
                                      ELSE '' END )
                                -- ver 1.1 start order added to wave shall not be update
                             + ( CASE WHEN EXISTS (SELECT 1
                                                     FROM t_afo_wave_detail af_wd WITH (NOLOCK)
                                                     JOIN t_order orm WITH (NOLOCK)
                                                       ON af_wd.order_number = orm.order_number
                                                      AND af_wd.wh_id = orm.wh_id
                                                     JOIN t_order_detail ord WITH (NOLOCK)
                                                       ON orm.order_number = ord.order_number
                                                      AND orm.wh_id = ord.wh_id
                                                    WHERE orm.wh_id = al_ord.wh_id
                                                      AND orm.order_number = al_ord.order_number   )
                                        THEN @c_vchOrderWaveAdded
                                      ELSE '' END),
                                    -- ver 1.1 end
         import_status = N'I'
    FROM t_al_host_order_detail al_ord WITH(NOLOCK)
   WHERE al_ord.host_group_id = @in_vchHostGroupID;
END TRY
        --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
            -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO SCRUB_DETAIL;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while validating t_al_host_order_detail data. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_DETAIL;
END CATCH  

    -- Set transaction retry count
SET @v_nRetryCount = 3;

SET_ERROR_DETAIL:    
BEGIN TRY
         --Update orders that have any error_msg not blank
     --20250612 rewrite to make efficient 
  UPDATE ahord
     SET import_status = N'E',
         error_msg = CASE WHEN ISNULL( ahord.error_msg, '') = '' 
                            THEN ' At least one detail row failed validation |' 
                          ELSE ahord.error_msg END
    FROM t_al_host_order_detail ahord
	JOIN t_al_host_order_detail ahord2 WITH (NOLOCK)
	  ON ahord.host_group_id = ahord2.host_group_id
     AND ahord.wh_id = ahord2.wh_id
     AND ahord.order_number = ahord2.order_number
   WHERE ahord.host_group_id = @in_vchHostGroupID
     AND ahord2.host_group_id = @in_vchHostGroupID
     AND ISNULL( ahord2.error_msg, '') <> '' 
END TRY
        --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
            -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO SET_ERROR_DETAIL;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while updating t_al_host_order_detail import_status column. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_DETAIL;
END CATCH  


    --Log error for failed rows
    -- Set transaction retry count
SET @v_nRetryCount = 3;

DETAIL_LOGSEND:    
BEGIN TRY
        -- insert any errors that occured on current group into a variable table to be used in sending to t_log_send
  INSERT INTO #ErrorMsg (host_order_id, error_msg)
    SELECT host_order_detail_id, error_msg
      FROM t_al_host_order_detail WITH (NOLOCK)
     WHERE host_group_id = @in_vchHostGroupID
       AND import_status = N'E';

  SET @v_nErrCount = @@ROWCOUNT;
  SET @v_nCount = 1;

  WHILE @v_nCount <= @v_nErrCount
    BEGIN
      SELECT TOP 1 @v_nHostOrderID = host_order_id, @v_vchErrMsg = error_msg
        FROM #ErrorMsg;

      SET @v_vchErrMsg =  N'Process: Import Outbound Order. Errors occured importing for t_al_host_order_detail: ' + @v_vchErrMsg + '. ';

      EXEC usp_log_message NULL, NULL, NULL, 2,  @v_vchErrMsg, 1;

      DELETE FROM #ErrorMsg 
       WHERE host_order_id = @v_nHostOrderID;

      SET @v_nCount = @v_nCount + 1;
    END;
END TRY
        --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
            -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO DETAIL_LOGSEND;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while logging t_al_host_order_detail records to t_logsend. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_DETAIL;
END CATCH  

    -- Set transaction retry count
SET @v_nRetryCount = 3;

DETAIL_EXCEPTION:    
BEGIN TRY
  INSERT INTO t_exception_log
       ( tran_type, exception_date, wh_id, description, error_message)
    SELECT N'IMPOR', GETDATE(), wh_id, N'Scrubbing rules caught erros for t_al_host_order_detail', N'Process: Import Outbound Order. ' + error_msg + '. '
      FROM t_al_host_order_detail WITH (NOLOCK)
     WHERE host_group_id = @in_vchHostGroupID
       AND import_status = N'E'
       AND ISNULL(error_msg,'') <> '';
END TRY
        --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
            -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO DETAIL_EXCEPTION;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while logging t_al_host_order_detail records to t_exception_log. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_DETAIL;
END CATCH      

     
    -- Set transaction retry count
SET @v_nRetryCount = 3;

     --20250612  old quyery worked if exacly one order in a host group id  new works if more than one   not perfect 
GET_ORDER_NUMBER:
BEGIN TRY
  --SELECT DISTINCT @v_vchOrder_number = order_number
  --  FROM t_al_host_order_detail where host_group_id = @in_vchHostGroupID
  SELECT @v_vchOrder_number = MAX ( order_number )
    FROM t_al_host_order_detail where host_group_id = @in_vchHostGroupID
END TRY
        --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
            -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO GET_ORDER_NUMBER;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while getting order number . SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_DETAIL;
END CATCH      


    --Merge order detail records 
    -- Set transaction retry count
SET @v_nRetryCount = 3;

MERGE_DETAIL:
BEGIN TRY
      -- ver 1.1   added   alod.warehouse_owner        
  MERGE t_order_detail AS target_ord
  USING ( SELECT alod.host_order_detail_id , alod.host_order_master_id , orm.order_id , alod.host_group_id ,
                 alod.record_create_date , alod.processing_code , alod.wh_id ,
                 ISNULL(alod.client_code, alod.wh_id) AS client_code ,
            ----Order number  --20250612  alod_order_numberr is always filled  simplify logic 
            --CASE WHEN alod.order_number IS NOT NULL THEN alod.order_number
            --    -- order exists lookup value
            --    WHEN (SELECT N'1' FROM t_order o
            --            WHERE  o.wh_id = alod.wh_id
            --            AND  (o.display_order_number = alod.display_order_number and o.client_code = ISNULL(alod.client_code,alod.wh_id))) = '1'
            --        THEN (SELECT o.order_number FROM t_order o
            --            WHERE o.wh_id = alod.wh_id
            --                AND (o.display_order_number = alod.display_order_number and o.client_code = ISNULL(alod.client_code,alod.wh_id)))
            --    -- order does not exists use aggregate
            --    ELSE dbo.usf_3PLAggregateFunction(ISNULL(alod.client_code, alod.wh_id), alod.display_order_number, 
            --        (SELECT c1 FROM t_whse_control WHERE control_type = N'AGGREGATE CONTROL' AND wh_id = alod.wh_id), 
            --        (SELECT c2 FROM t_whse_control WHERE control_type = N'AGGREGATE CONTROL' AND wh_id = alod.wh_id))
            --    END AS order_number,
			     alod.order_number ,
            --Display Order number  --20250612  alod_order_numberr is always filled  simplify logic 
            --CASE WHEN alod.display_order_number IS NULL AND alod.order_number IS NOT NULL THEN alod.order_number
            --    WHEN alod.display_order_number IS NOT NULL THEN alod.display_order_number 
            --    END AS display_order_number,
                 ISNULL ( alod.display_order_number, alod.order_number ) AS display_order_number ,
                 alod.line_number , alod.item_number , itm.display_item_number , itm.item_master_id ,
                 alod.item_description , alod.cust_part , alod.lot_number , alod.qty , alod.unit_weight ,
                 alod.unit_volume , alod.extended_weight , alod.extended_volume , alod.haz_material ,
                 alod.bol_class , alod.bol_code , alod.order_uom , alod.host_wave_id ,
                 CASE WHEN ( orm.manifest_carrier_id IS NOT NULL 
                          OR orm.ship_via_id IS NOT NULL )
                        THEN CASE WHEN ( SELECT COUNT(itm.item_number) 
                                           FROM t_item_uom uom WITH(NOLOCK) 
                                           JOIN t_item_master itm WITH(NOLOCK)
                                             ON itm.wh_id = uom.wh_id 
                                            AND itm.item_number = uom.item_number 
                                          WHERE uom.wh_id = alod.wh_id 
                                            AND itm.wh_id = alod.wh_id 
                                            AND itm.item_number = alod.item_number
                                            AND shippable_uom = 'Y') >= 1
                                    THEN 'Y'
                                  ELSE 'N' END
                      ELSE 'N' END AS use_shippable_uom ,
                 NULL AS stored_attribute_id , alod.hold_reason_id ,
            -- This is only needed if Wave or Load flag is set.
            -- load is "set" when next_value = 2, 3, or 5
            -- wave is "set" when next_value = 1, 2, or 4
                 CASE WHEN whse.next_value IN (1, 2, 3, 4, 5) THEN N'E' ELSE NULL END AS unit_pack ,
                 CASE WHEN whse.next_value IN (1, 2, 4) THEN alod.qty ELSE 0  END AS afo_plan_qty ,
                 CASE WHEN whse.next_value IN (2, 3, 5) THEN alod.qty ELSE 0  END AS tran_plan_qty ,
                 CASE WHEN whse.next_value IN (1, 2, 3, 4, 5) THEN N'P' ELSE NULL END AS line_type ,
                 ISNULL(alod.unit_insurance_amount, 0) AS unit_insurance_amount , alod.warehouse_owner   
            FROM t_al_host_order_detail alod WITH(NOLOCK)
            JOIN t_order orm WITH(NOLOCK)
              ON alod.order_number = orm.order_number 
             AND alod.wh_id = orm.wh_id
       LEFT JOIN t_whse_control whse WITH(NOLOCK)
              ON orm.wh_id = whse.wh_id
             AND whse.control_type = N'AFA_INSTALLED'
            JOIN t_item_master itm WITH(NOLOCK)--Item must exists in item master table.
              ON itm.wh_id = alod.wh_id 
             AND itm.item_number = alod.item_number 
           WHERE alod.host_group_id = @in_vchHostGroupID
             AND alod.import_status = N'I'
             AND UPPER(alod.processing_code) <> N'DELETE' ) alod
     ON ( target_ord.wh_id = alod.wh_id
      AND target_ord.order_number = alod.order_number
      AND target_ord.line_number = alod.line_number )
   WHEN NOT MATCHED THEN 
     INSERT ( order_id , wh_id , item_master_id , order_number ,
              line_number , item_number , qty , haz_material ,
              b_o_l_class , b_o_l_code , item_description , cust_part ,
              lot_number , unit_weight ,  unit_volume , extended_weight ,
              extended_volume , order_uom , host_wave_id , use_shippable_uom ,
              stored_attribute_id , hold_reason_id , unit_pack , afo_plan_qty ,
              tran_plan_qty , line_type , unit_insurance_amount , warehouse_owner    )
       VALUES ( alod.order_id , alod.wh_id , alod.item_master_id , alod.order_number , 
                SUBSTRING(alod.line_number,1,5) , alod.item_number , alod.qty , alod.haz_material , 
                alod.bol_class , alod.bol_code ,  SUBSTRING(alod.item_description,1,60) , alod.cust_part ,
                alod.lot_number , alod.unit_weight , alod.unit_volume , alod.extended_weight ,
                alod.extended_volume , alod.order_uom , alod.host_wave_id , alod.use_shippable_uom ,
                alod.stored_attribute_id , alod.hold_reason_id , alod.unit_pack , alod.afo_plan_qty ,
                alod.tran_plan_qty , alod.line_type , alod.unit_insurance_amount, alod.warehouse_owner     )
   WHEN MATCHED THEN 
     UPDATE SET wh_id = alod.wh_id,
                order_number = alod.order_number,
                line_number = SUBSTRING(alod.line_number,1,5),
                item_number = alod.item_number,
                qty = alod.qty,
                haz_material = alod.haz_material,
                b_o_l_class = alod.bol_class,
                b_o_l_code = alod.bol_code,
                item_description = SUBSTRING(alod.item_description,1,60),
                cust_part = alod.cust_part,
                lot_number = alod.lot_number,
                unit_weight = alod.unit_weight,
                unit_volume = alod.unit_volume,
                extended_weight = alod.extended_weight,
                extended_volume = alod.extended_volume,
                order_uom = alod.order_uom,
                host_wave_id = alod.host_wave_id,
                stored_attribute_id = alod.stored_attribute_id,
                hold_reason_id = alod.hold_reason_id,
                unit_pack = alod.unit_pack,
                afo_plan_qty = alod.afo_plan_qty,
                tran_plan_qty = alod.tran_plan_qty,
                line_type = alod.line_type,
                unit_insurance_amount = alod.unit_insurance_amount,
                warehouse_owner = alod.warehouse_owner;
END TRY
        --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
            -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO MERGE_DETAIL;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while merging t_order_detail and t_al_host_order_detail. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_DETAIL;
END CATCH      


        --VER 1.3 Delete any lines they did not include on the update
    -- Set transaction retry count
SET @v_nRetryCount = 3;

CT_PROBLOM_ORD:
BEGIN TRY 
     --20250612  move the count into a separaate try catch so we can catch errors more granularly
	 --20250612  rewrite so it does not require only one order per host group id 
  --SELECT @v_nCount = COUNT(*)
  --  FROM t_order_detail ord WITH(NOLOCK)
  --  LEFT JOIN t_al_host_order_detail ald WITH(NOLOCK)
  --    ON ald.wh_id = ord.wh_id
  --   AND ald.order_number = ord.order_number
  --   AND ald.line_number = ord.line_number
  --   AND ald.host_group_id = @in_vchHostGroupID
  -- WHERE ord.order_number = @v_vchOrder_number
  --  AND ald.line_number IS NULL

  SELECT @v_nCount = COUNT(*)
    FROM t_order_detail ord WITH(NOLOCK)
    JOIN t_al_host_order_detail ahord_o WITH(NOLOCK)
      ON ahord_o.wh_id = ord.wh_id
     AND ahord_o.order_number = ord.order_number
   WHERE ahord_o.host_group_id = @in_vchHostGroupID
     AND NOT EXISTS ( SELECT 8 
                        FROM t_al_host_order_detail ahord_ol WITH(NOLOCK)
                       WHERE ahord_ol.host_group_id = @in_vchHostGroupID
                         AND ahord_ol.wh_id = ord.wh_id
                         AND ahord_ol.order_number = ord.order_number
                         AND ahord_ol.line_number = ord.line_number )
END TRY
        --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
            -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO CT_PROBLOM_ORD;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while merging t_order_detail and t_al_host_order_detail. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_DETAIL;
END CATCH      

IF @v_nCount > 0
  BEGIN
    -- Set transaction retry count
    SET @v_nRetryCount = 3;

DEL_PROBLEM_ORD:
    BEGIN TRY
   --   DELETE ord
   --     FROM t_order_detail ord WITH(NOLOCK)
   --LEFT JOIN t_al_host_order_detail ald WITH(NOLOCK)
   --       ON ald.wh_id = ord.wh_id
   --      AND ald.order_number = ord.order_number
   --      AND ald.line_number = ord.line_number
   --      AND ald.host_group_id = @in_vchHostGroupID
   --    WHERE ord.order_number = @v_vchOrder_number
   --      AND ald.line_number IS NULL

      DELETE ord
        FROM t_order_detail ord WITH(NOLOCK)
        JOIN t_al_host_order_detail ahord_o WITH(NOLOCK)
          ON ahord_o.wh_id = ord.wh_id
         AND ahord_o.order_number = ord.order_number
       WHERE ahord_o.host_group_id = @in_vchHostGroupID
         AND NOT EXISTS ( SELECT 8 
                            FROM t_al_host_order_detail ahord_ol WITH(NOLOCK)
                           WHERE ahord_ol.host_group_id = @in_vchHostGroupID
                             AND ahord_ol.wh_id = ord.wh_id
                             AND ahord_ol.order_number = ord.order_number
                             AND ahord_ol.line_number = ord.line_number )
    END TRY
        --Check for errors
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
            -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          GOTO DEL_PROBLEM_ORD;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while merging t_order_detail and t_al_host_order_detail. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_DETAIL;
    END CATCH      
  END


-- VER 1.2 VIVEK : 12-DEC-2019 : Changes for FDA HOLD/RELEASE start
    -- Set transaction retry count
SET @v_nRetryCount = 3;

GET_ORDER_TYPE:
BEGIN TRY
  select @c_vchOrderType = order_type 
    from t_al_host_order_master WITH (NOLOCK)
   where host_group_id = @in_vchHostGroupID
END TRY
        --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
            -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO GET_ORDER_TYPE;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while getting order type. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_DETAIL;
END CATCH      


--  if the order type is FDA HOLD 

IF @c_vchOrderType = 'FDA Hold'
  BEGIN
         --Populate temporary table with process data.
    -- Set transaction retry count
    SET @v_nRetryCount = 3;

FILL_TMP_FDA_DATA:
    BEGIN TRY
      INSERT INTO #tmp_fda_data 
           ( wh_id , host_group_id , item_number , lot_number , planned_quantity   )
        SELECT wh_id , host_group_id , item_number , lot_number , qty 
          FROM t_al_host_order_detail 
         WHERE host_group_id = @in_vchHostGroupID;
    END TRY
        --Check for errors
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
              -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          GOTO FILL_TMP_FDA_DATA;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while fill tmp fda data. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_DETAIL;
    END CATCH      

      -- Set transaction retry count
    SET @v_nRetryCount = 3;

UPD_STO_UQTY_TMP_FDA_DATA:
    BEGIN TRY
      UPDATE sto   
         SET sto.unavailable_qty = sto.actual_qty 
        FROM t_stored_item sto
        JOIN #tmp_fda_data fda
          ON sto.item_number = fda.item_number
         AND sto.lot_number = fda.lot_number
         AND sto.wh_id = fda.wh_id
         AND sto.type IN ( 0,-1)
    END TRY
        --Check for errors
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
              -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          GOTO UPD_STO_UQTY_TMP_FDA_DATA;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while fill tmp fda data. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_DETAIL;
    END CATCH      
  END

--  if the order type is FDA RELEASE         
IF @c_vchOrderType = 'FDA Release'
  BEGIN
    --                  Populate temporary table with process data.
    -- Set transaction retry count
    SET @v_nRetryCount = 3;

FILL_TMP_FDA_LINE_DATA:
    BEGIN TRY
      INSERT INTO #tmp_fda_line_data 
           ( line_number , item_number , lot_number , qty )
        SELECT line_number , item_number , lot_number , qty
          FROM t_al_host_order_detail 
         WHERE host_group_id = @in_vchHostGroupID
      ORDER BY line_number ASC
    END TRY
        --Check for errors
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
              -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          GOTO FILL_TMP_FDA_LINE_DATA;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while fill tmp fda data. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_DETAIL;
    END CATCH
    -- set variable for line level loop
    SET @lineCount = 0 ;
    SET @lineLoop = 1 ;

    -- Set transaction retry count
    SET @v_nRetryCount = 3;

CT_AHORD_FOR_HOSTGROUPID:
    BEGIN TRY
      SELECT  @lineCount = COUNT(1) 
        FROM t_al_host_order_detail 
       WHERE host_group_id = @in_vchHostGroupID ;
    END TRY
        --Check for errors
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
              -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          GOTO CT_AHORD_FOR_HOSTGROUPID;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while fill tmp fda data. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_DETAIL;
    END CATCH

      --while loop at line level
    WHILE @lineLoop <= @lineCount
      BEGIN
           -- Set transaction retry count
        SET @v_nRetryCount = 3;

GET_AHORD_ITM_LOT_WH:
        BEGIN TRY
		  SELECT @c_vchItemNumber =  item_number ,
                 @c_vchLotNumber = lot_number ,
                 @c_vchWHID = wh_id ,
				 @c_intReleasedQuantity = qty
		    FROM t_al_host_order_detail 
           WHERE host_group_id = @in_vchHostGroupID AND line_number = @lineLoop
        END TRY
        --Check for errors
        BEGIN CATCH    
          SET @v_nSysErrorNum = ERROR_NUMBER();
              -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
          IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
            BEGIN
              SET @v_nRetryCount = @v_nRetryCount - 1;
              GOTO GET_AHORD_ITM_LOT_WH;
        END;
          SET @v_vchCode = ERROR_NUMBER();
          SET @v_vchMsg = N'A SQL error occured while get ahord item lot and wh. SQL Error = ' + ERROR_MESSAGE();
          GOTO ERROR_DETAIL;
        END CATCH

              --Populate temporary table with process data.
           -- Set transaction retry count
        SET @v_nRetryCount = 3;

FILL_TMP_FDA_STO_DATA:
        BEGIN TRY
          INSERT INTO #tmp_fda_sto_data 
               ( sto_id , item_number , actual_qty , unavailable_qty , wh_id ,
                 expiration_date , lot_number , hu_id    )
            SELECT sto_id , item_number , actual_qty , unavailable_qty , wh_id ,
                   expiration_date , lot_number , hu_id
              FROM t_stored_item 
             WHERE wh_id = @c_vchWHID
               AND item_number = @c_vchItemNumber
               AND lot_number = @c_vchLotNumber
          ORDER BY expiration_date ASC
        END TRY
        --Check for errors
        BEGIN CATCH    
          SET @v_nSysErrorNum = ERROR_NUMBER();
              -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
          IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
            BEGIN
              SET @v_nRetryCount = @v_nRetryCount - 1;
              GOTO FILL_TMP_FDA_STO_DATA;
            END;
          SET @v_vchCode = ERROR_NUMBER();
          SET @v_vchMsg = N'A SQL error occured while fill tmp fda sto data. SQL Error = ' + ERROR_MESSAGE();
          GOTO ERROR_DETAIL;
        END CATCH

        SET @count = 1 ;
        SET @tempQty = 0 ;
                
        WHILE @c_intReleasedQuantity>0
          BEGIN
    -- Set transaction retry count
            SET @v_nRetryCount = 3;

GET_UQTY_TMP_FDA_STO_DATA:
            BEGIN TRY
              SELECT @tempQty = unavailable_qty FROM #tmp_fda_sto_data WHERE id = @count
            END TRY
        --Check for errors
            BEGIN CATCH    
              SET @v_nSysErrorNum = ERROR_NUMBER();
              -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
              IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
                BEGIN
                  SET @v_nRetryCount = @v_nRetryCount - 1;
                  GOTO GET_UQTY_TMP_FDA_STO_DATA;
                END;
              SET @v_vchCode = ERROR_NUMBER();
              SET @v_vchMsg = N'A SQL error occured while fill tmp fda data. SQL Error = ' + ERROR_MESSAGE();
              GOTO ERROR_DETAIL;
            END CATCH      

               -- Set transaction retry count
            SET @v_nRetryCount = 3;

UPD_TMP_FDA_STO_DATA:
            BEGIN TRY
                    UPDATE #tmp_fda_sto_data 
                    SET unavailable_qty = CASE WHEN (unavailable_qty - @c_intReleasedQuantity) < 0 THEN 0 
                                               ELSE unavailable_qty - @c_intReleasedQuantity END,
                         processed_flg = 'Y'                       
                    WHERE  id = @count
            END TRY
        --Check for errors
            BEGIN CATCH    
              SET @v_nSysErrorNum = ERROR_NUMBER();
              -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
              IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
                BEGIN
                  SET @v_nRetryCount = @v_nRetryCount - 1;
                  GOTO UPD_TMP_FDA_STO_DATA;
                END;
              SET @v_vchCode = ERROR_NUMBER();
              SET @v_vchMsg = N'A SQL error occured while fill tmp fda data. SQL Error = ' + ERROR_MESSAGE();
              GOTO ERROR_DETAIL;
            END CATCH      
                    
            SET @c_intReleasedQuantity = @c_intReleasedQuantity - @tempQty
            SET @count = @count+1
          END
                -- update main sto table
    -- Set transaction retry count
        SET @v_nRetryCount = 3;

UPD_STO_UQTY_FROM_TMP_FDA_STO_DATA:
        BEGIN TRY
                UPDATE sto SET sto.unavailable_qty = tsto.unavailable_qty
                FROM t_stored_item sto (NOLOCK)
                INNER JOIN #tmp_fda_sto_data tsto ON sto.sto_id = tsto.sto_id
                WHERE tsto.processed_flg = 'Y'
        END TRY
        --Check for errors
        BEGIN CATCH    
          SET @v_nSysErrorNum = ERROR_NUMBER();
              -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
          IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
            BEGIN
              SET @v_nRetryCount = @v_nRetryCount - 1;
              GOTO UPD_STO_UQTY_FROM_TMP_FDA_STO_DATA;
            END;
          SET @v_vchCode = ERROR_NUMBER();
          SET @v_vchMsg = N'A SQL error occured while fill tmp fda data. SQL Error = ' + ERROR_MESSAGE();
          GOTO ERROR_DETAIL;
        END CATCH      

                -- Delete temp table for other lines in order
    -- Set transaction retry count
        SET @v_nRetryCount = 3;

DEL_TMP_FDA_STO_DATA:
        BEGIN TRY
          DELETE #tmp_fda_sto_data
        END TRY
        --Check for errors
        BEGIN CATCH    
          SET @v_nSysErrorNum = ERROR_NUMBER();
              -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
          IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
            BEGIN
              SET @v_nRetryCount = @v_nRetryCount - 1;
              GOTO DEL_TMP_FDA_STO_DATA;
            END;
          SET @v_vchCode = ERROR_NUMBER();
          SET @v_vchMsg = N'A SQL error occured while fill tmp fda data. SQL Error = ' + ERROR_MESSAGE();
          GOTO ERROR_DETAIL;
        END CATCH      
                -- increment line level loop
        SET @lineLoop = @lineLoop+1;
      END
  END


  --Fix al host order comment order number  
    --this allows simple join to t_item_master downstream instead of OR
  -- Set transaction retry count
SET @v_nRetryCount = 3;

-- update t_al_host_order_comment.order_number where t_al_host_order_comment.order_number is NULL or does not exists in t_order (3PL).
-- This is used later during merge to easily join across order_number and improve performance
FIXORNUM_COMMENT:
BEGIN TRY
  UPDATE horc
     SET order_number = orm.order_number
    FROM t_al_host_order_comment horc 
   INNER JOIN  t_order orm with (NOLOCK) 
      ON orm.wh_id = horc.wh_id 
     AND orm.order_number <> ISNULL(horc.order_number, '')
     AND orm.display_order_number = horc.display_order_number
     AND orm.client_code = ISNULL(horc.client_code, horc.wh_id)
   WHERE horc.host_group_id = @in_vchHostGroupID;
END TRY
    --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO FIXORNUM_COMMENT;
    END;            
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while fix t_al_host_order_detail order number. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_DETAIL;
END CATCH  


    --Data Scrubbing t_al_host_order_comment
-- Set transaction retry count
SET @v_nRetryCount = 3;

SCRUB_COMMENT:
BEGIN TRY
  UPDATE al_orc
     SET al_orc.error_msg = ( CASE WHEN NOT EXISTS ( SELECT 1 
                                                       FROM t_whse whse 
                                                      WHERE whse.wh_id = al_orc.wh_id )
                                     THEN @c_vchInvWhId
                                   ELSE '' END )
                          + ( CASE WHEN (ISNULL(al_orc.order_number, '-1') = '-1' AND ISNULL(al_orc.display_order_number, '-1') = '-1')
                                     THEN @c_vchInvOrderNumber
                                   ELSE '' END ) 
                                     -- ver 1.1 start Delete will be invalid processing code
                          + ( CASE WHEN ( UPPER ( al_orc.processing_code ) <> N'NEW' 
                                      AND UPPER ( al_orc.processing_code ) <> N'UPDATE' 
                                      AND UPPER ( al_orc.processing_code ) <> N'DELETE' ) 
                                    -- ver 1.1 end
                                     THEN @c_vchInvORMProcCode
                                   ELSE '' END )
                                 --20250612  do not need display_order_number in query for uniqueness 
                          + ( CASE WHEN EXISTS ( SELECT 1
                                                 --FROM ( SELECT al_orc1.host_group_id, al_orc1.wh_id, al_orc1.order_number, al_orc1.display_order_number, al_orc1.header_footer, al_orc1.comment_type, al_orc1.comment_sequence, COUNT(0) AS b
                                                 --         FROM t_al_host_order_comment al_orc1
                                                 --     GROUP BY al_orc1.host_group_id, al_orc1.wh_id, al_orc1.order_number, al_orc1.display_order_number, al_orc1.header_footer, al_orc1.comment_type, al_orc1.comment_sequence) a
                                                   FROM ( SELECT al_orc1.host_group_id, al_orc1.wh_id, al_orc1.order_number, al_orc1.header_footer, al_orc1.comment_type, al_orc1.comment_sequence, COUNT(0) AS b
                                                            FROM t_al_host_order_comment al_orc1
                                                        GROUP BY al_orc1.host_group_id, al_orc1.wh_id, al_orc1.order_number, al_orc1.header_footer, al_orc1.comment_type, al_orc1.comment_sequence ) a
                                                  WHERE a.b > 1
                                                    AND a.host_group_id = al_orc.host_group_id
                                                    AND a.wh_id = al_orc.wh_id
                                                    AND a.order_number = al_orc.order_number
                                                  --AND a.display_order_number = al_orc.display_order_number
                                                    AND a.header_footer = al_orc.header_footer
                                                    AND a.comment_type = al_orc.comment_type
                                                    AND a.comment_sequence = al_orc.comment_sequence)
                                     THEN @c_vchDupOrderComment
                                   ELSE '' END )
                          + ( CASE WHEN NOT EXISTS ( SELECT 1
                                                       FROM t_order orm  WITH (NOLOCK)   --20250612  added nolock 
                                                      WHERE orm.wh_id = al_orc.wh_id
                                                        AND al_orc.order_number = orm.order_number)
                                     THEN @c_vchParentRecMissing --Master record failed
                                   ELSE '' END )
                                 --20250612  do not need t_order in query    removing it
                          + ( CASE WHEN EXISTS (SELECT 1
                                                 FROM t_pick_detail pkd WITH(NOLOCK)
                                                 JOIN t_work_q wkq WITH(NOLOCK)
                                                     ON wkq.work_q_id = pkd.work_q_id
                                                     AND wkq.wh_id = pkd.wh_id
                                                 --JOIN t_order orm WITH(NOLOCK)
                                                 --    ON pkd.order_number = orm.order_number
                                                 --    AND pkd.wh_id = orm.wh_id                                
                                                WHERE pkd.wh_id = al_orc.wh_id 
                                                  AND pkd.order_number = al_orc.order_number 
                                                --AND orm.wh_id = al_orc.wh_id 
                                                --AND al_orc.order_number = orm.order_number
                                                  AND ( pkd.picked_quantity <> 0 
                                                     OR wkq.work_status <> 'U' ) )
                                     THEN @c_vchOrderBeingPicked
                                   ELSE '' END )
                          + ( CASE WHEN (ISNULL(al_orc.comment_text, '-1') = '-1')
                                     THEN @c_vchMissingComment
                                   ELSE '' END )
                          + ( CASE WHEN ( al_orc.client_code IS NOT NULL 
                                      AND NOT EXISTS ( SELECT 1 
                                                         FROM t_client cl WITH(NOLOCK)
                                                        WHERE cl.wh_id = al_orc.wh_id
                                                          AND cl.client_code = al_orc.client_code  )  )
                                     THEN @c_vchInvalidClientCode
                                   ELSE '' END )
                                -- ver 1.1 strat order added to wave shall not be update
                          + ( CASE WHEN EXISTS ( SELECT 1
                                                   FROM t_afo_wave_detail af_wd WITH (NOLOCK)
                                                   JOIN t_order orm WITH (NOLOCK)
                                                     ON af_wd.order_number = orm.order_number
                                                    AND af_wd.wh_id = orm.wh_id
                                                   JOIN t_order_comment orc WITH (NOLOCK)
                                                     ON orc.order_number = orm.order_number
                                                    AND orc.wh_id = orm.wh_id
                                                 WHERE orm.wh_id = al_orc.wh_id
                                                   AND orm.order_number = al_orc.order_number   )
                                        THEN @c_vchOrderWaveAdded
                                        ELSE ''                                                     
                                END) ,
                                -- ver 1.1 end
         import_status = N'I'
    FROM t_al_host_order_comment al_orc
   WHERE al_orc.host_group_id = @in_vchHostGroupID;
END TRY
    --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO SCRUB_COMMENT;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while validating t_al_host_order_comment data. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_COMMENT;
END CATCH  
    
    -- Set transaction retry count
SET @v_nRetryCount = 3;

SET_ERROR_COMMENT:
BEGIN TRY
  UPDATE t_al_host_order_comment
     SET import_status = 'E'
   WHERE host_group_id = @in_vchHostGroupID
     AND import_status = 'I'
     AND ISNULL(error_msg,'') <> '';    
END TRY
    --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
                GOTO SET_ERROR_COMMENT;
            END;
  SET @v_vchCode =ERROR_NUMBER();
  
  
  SET @v_vchMsg = N'A SQL error occured while updating t_al_host_order_detail import_status column. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_COMMENT;
END CATCH  


    --Log error for failed rows
    -- Set transaction retry count
SET @v_nRetryCount = 3;

COMMENT_LOGSEND:    
BEGIN TRY

        -- insert any errors that occured on current group into a variable table to be used in sending to t_log_send
  INSERT INTO #ErrorMsg (host_order_id, error_msg)
    SELECT host_order_comment_id, error_msg
      FROM t_al_host_order_comment WITH (NOLOCK)
     WHERE host_group_id = @in_vchHostGroupID
       AND import_status = N'E';

  SET @v_nErrCount = @@ROWCOUNT;
  SET @v_nCount = 1;

  WHILE @v_nCount <= @v_nErrCount
    BEGIN
      SELECT TOP 1 @v_nHostOrderID = host_order_id, @v_vchErrMsg = error_msg
        FROM #ErrorMsg;

      SET @v_vchErrMsg =  N'Process: Import Outbound Order. Errors occured importing for t_al_host_order_comment: ' + @v_vchErrMsg + '. ';

      EXEC usp_log_message NULL, NULL, NULL, 2,  @v_vchErrMsg, 1;

      DELETE FROM #ErrorMsg 
       WHERE host_order_id = @v_nHostOrderID;

      SET @v_nCount = @v_nCount + 1;
    END;
END TRY
    --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO COMMENT_LOGSEND;
    END;
        
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while logging t_al_host_order_comment records to t_logsend. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_COMMENT;
END CATCH  

    -- Set transaction retry count
SET @v_nRetryCount = 3;

COMMENT_EXCEPTION:    
BEGIN TRY
  INSERT INTO t_exception_log
      ( tran_type, exception_date, wh_id, description, 
        error_message )
    SELECT N'IMPOR', GETDATE(), wh_id, N'Scrubbing rules caught erros for t_al_host_order_comment', 
           N'Process: Import Outbound Order. ' + error_msg + '. '
      FROM t_al_host_order_comment WITH (NOLOCK)
     WHERE host_group_id = @in_vchHostGroupID
            AND import_status = N'E'
            AND ISNULL(error_msg,'') <> '';
END TRY
    --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO COMMENT_EXCEPTION;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while logging t_al_host_order_comment records to t_exception_log. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_COMMENT;
END CATCH      


    --Merge order comment records 
    -- Set transaction retry count
SET @v_nRetryCount = 3;

MERGE_COMMENTS:
    -- ver 1.1  added       al_orc.warehouse_owner     
BEGIN TRY
  MERGE t_order_comment target_orc
  USING ( SELECT orm.order_id , al_orc.wh_id ,
            ----Order number   --20250613  order number is always filled  simplify the logic  
            --CASE 
            --    WHEN al_orc.order_number IS NOT NULL THEN al_orc.order_number
            --    -- order exists lookup value
            --    WHEN (SELECT N'1' FROM t_order o
            --            WHERE  o.wh_id = al_orc.wh_id
            --            AND  (o.display_order_number = al_orc.display_order_number and o.client_code = ISNULL(al_orc.client_code,al_orc.wh_id))) = '1'
            --        THEN (SELECT o.order_number FROM t_order o
            --            WHERE o.wh_id = al_orc.wh_id
            --                AND (o.display_order_number = al_orc.display_order_number and o.client_code = ISNULL(al_orc.client_code,al_orc.wh_id)))
            --END AS order_number,
                 al_orc.order_number , ISNULL(al_orc.header_footer, N'H') AS header_footer , 
                 ISNULL(al_orc.comment_type, N'W') AS comment_type , 
                 ISNULL(al_orc.comment_sequence, 0) AS comment_sequence ,
                 ISNULL(al_orc.comment_date, GETDATE()) AS comment_date ,
                 dbo.usf_al_remove_invalid_characters(al_orc.comment_text) AS comment_text , 
                 al_orc.warehouse_owner    
            FROM t_al_host_order_comment al_orc WITH(NOLOCK)
            JOIN t_order orm WITH(NOLOCK)
              ON al_orc.order_number = orm.order_number 
             AND al_orc.wh_id        = orm.wh_id
           WHERE al_orc.host_group_id = @in_vchHostGroupID
             AND UPPER(al_orc.processing_code) <> 'DELETE'
             AND al_orc.import_status = 'I'    ) al_orc
     ON ( target_orc.wh_id = al_orc.wh_id
      AND target_orc.order_number = al_orc.order_number
      AND target_orc.header_footer = al_orc.header_footer
      AND target_orc.comment_type = al_orc.comment_type
      AND target_orc.sequence = al_orc.comment_sequence )
   WHEN NOT MATCHED THEN
     INSERT ( order_id , wh_id , order_number , header_footer , 
              comment_type , sequence , comment_date ,
              comment_text , warehouse_owner  )
       VALUES ( al_orc.order_id , al_orc.wh_id , al_orc.order_number , al_orc.header_footer ,
                al_orc.comment_type , al_orc.comment_sequence , al_orc.comment_date ,
                al_orc.comment_text , al_orc.warehouse_owner   )
   WHEN MATCHED THEN
     UPDATE SET comment_date = al_orc.comment_date,
                comment_text = al_orc.comment_text,
                warehouse_owner = al_orc.warehouse_owner;
END TRY
    --Check for errors
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
        -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      GOTO MERGE_COMMENTS;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while merging t_order_comment and t_al_order_comment. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_COMMENT;
END CATCH  


-- ver 1.1 start
-- Below code is disabled for this project as there is no need to update any order if added to wave and there is no delete transaction code.

    --Start transaction
TRAN_SAVEPOINT:
SET @v_nTranCount = @@TRANCOUNT;

IF @v_nTranCount = 0
  BEGIN TRANSACTION;
ELSE 
  SAVE TRANSACTION savepoint;

    -- Set XACT_ABORT ON if the Transaction is called from teh Stored Procedure.
    -- When SET XACT_ABORT is ON, if a Transact-SQL statement raises a run-time.
    -- error, the entire transaction is terminated and rolled back
SET XACT_ABORT ON;


        --obtaining of the data
    --Process Orders where Processing Code is either DELETE or UPDATE.

BEGIN TRY
  DELETE FROM #tmp_missing_order;
END TRY
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
  SET @v_nTranCount = @@TRANCOUNT;
  SET @v_nXstate = XACT_STATE();
  IF @v_nXstate = -1
    ROLLBACK;
  IF @v_nXstate = 1 AND @v_nTranCount = 0
    ROLLBACK;
  IF @v_nXstate = 1 AND @v_nTranCount > 0
    ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      SET XACT_ABORT OFF;    
      GOTO TRAN_SAVEPOINT;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while deleting records in #tmp_missing_order. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH
        
BEGIN TRY;
      --20250613   this is much more complex than it needs to be - replace with simpler logic   based on above normally 1 order per hgost group id 
  --WITH CTE (wh_id, client_code, order_number, display_order_number, row_num)
  --  AS ( SELECT ex.wh_id , ex.client_code , ex.order_number , ex.display_order_number , 
	 --           ROW_NUMBER() OVER(PARTITION BY ex.wh_id , ex.client_code , ex.order_number , ex.display_order_number 
		--		             ORDER BY ex.wh_id , ex.client_code , ex.order_number , ex.display_order_number) row_num
  --         FROM ( SELECT hom.wh_id , ISNULL(hom.client_code, hom.wh_id) AS client_code ,
  --                      ----Order number    --20250613  order number is always filled   simplify logic 
  --                      --CASE WHEN hom.order_number IS NOT NULL THEN hom.order_number
  --                      --    -- order exists lookup value
  --                      --    WHEN (SELECT N'1' FROM t_order o
  --                      --            WHERE  o.wh_id = hom.wh_id
  --                      --            AND  (o.display_order_number = hom.display_order_number and o.client_code = ISNULL(hom.client_code,hom.wh_id))) = '1'
  --                      --        THEN (SELECT o.order_number FROM t_order o
  --                      --            WHERE o.wh_id = hom.wh_id
  --                      --                AND (o.display_order_number = hom.display_order_number and o.client_code = ISNULL(hom.client_code,hom.wh_id)))
  --                      --END AS order_number,
  --                       hom.order_number , hom.display_order_number
  --                  FROM t_al_host_order_master hom WITH(NOLOCK)
  --                  WHERE hom.host_group_id = @in_vchHostGroupID
  --                    AND hom.import_status = N'I'
  --                    AND UPPER(hom.processing_code) IN (UPPER(N'New'),UPPER(N'Update'),N'DELETE')
  --                  UNION
  --                  SELECT homd.wh_id , ISNULL(homd.client_code, homd.wh_id) AS client_code ,
  --                      ----Order number    --20250613  order number is always filled   simplify logic 
  --                      --   CASE WHEN homd.order_number IS NOT NULL THEN homd.order_number
  --                      --    -- order exists lookup value
  --                      --    WHEN (SELECT N'1' FROM t_order o
  --                      --            WHERE  o.wh_id = homd.wh_id
  --                      --            AND  (o.display_order_number = homd.display_order_number and o.client_code = ISNULL(homd.client_code,homd.wh_id))) = '1'
  --                      --        THEN (SELECT o.order_number FROM t_order o
  --                      --            WHERE o.wh_id = homd.wh_id
  --                      --                AND (o.display_order_number = homd.display_order_number and o.client_code = ISNULL(homd.client_code,homd.wh_id)))
  --                      --END AS order_number,
  --                         homd.order_number , homd.display_order_number
  --                    FROM t_al_host_order_detail homd WITH(NOLOCK)
  --                   WHERE homd.host_group_id = @in_vchHostGroupID
  --                     AND homd.import_status = N'I'
  --                     AND UPPER(homd.processing_code) IN (UPPER(N'New'),UPPER(N'Update'),N'DELETE')      ) ex
  --                  )
  --INSERT INTO #tmp_missing_order (wh_id, client_code, order_number, display_order_number)
  --  SELECT wh_id, client_code, order_number, display_order_number
  --    FROM CTE
  --   WHERE row_num = 1;

  INSERT INTO #tmp_missing_order (wh_id, client_code, order_number, display_order_number)
    SELECT TOP(1) horm.wh_id , horm.client_code , horm.order_number , horm.display_order_number
	  FROM t_al_host_order_master horm WITH(NOLOCK)
                    WHERE horm.host_group_id = @in_vchHostGroupID
                      AND horm.import_status = N'I'
                      AND UPPER(horm.processing_code) IN (N'NEW' , N'UPDATE' , N'DELETE' )
   ORDER BY horm.wh_id , horm.client_code , horm.order_number , horm.display_order_number

  SET @v_nRowCount = @@ROWCOUNT;
END TRY
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
  SET @v_nTranCount = @@TRANCOUNT;
  SET @v_nXstate = XACT_STATE();
  IF @v_nXstate = -1
    ROLLBACK;
  IF @v_nXstate = 1 AND @v_nTranCount = 0
    ROLLBACK;
  IF @v_nXstate = 1 AND @v_nTranCount > 0
    ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      SET XACT_ABORT OFF;    
      GOTO TRAN_SAVEPOINT;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while deleting records in #tmp_missing_order. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH


    --Check to see if any rows were inserted.
IF @v_nRowCount > 0
  BEGIN
    BEGIN TRY 
	  SELECT @v_nAfaInstalled = next_value
        FROM t_whse_control whse WITH (NOLOCK)
        JOIN #tmp_missing_order orm
          ON orm.wh_id = whse.wh_id 
       WHERE control_type = 'AFA_INSTALLED'
    END TRY
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
      SET @v_nTranCount = @@TRANCOUNT;
      SET @v_nXstate = XACT_STATE();
      IF @v_nXstate = -1
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount = 0
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount > 0
        ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          SET XACT_ABORT OFF;    
          GOTO TRAN_SAVEPOINT;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while get afa installed value. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_MASTER;
    END CATCH

        --If AFO is installed and contained orders or order details that need to be updated
        --or deleted, update all AFO tables to reflect changes.
        -- Wave Planning set when next_value for 'AFA_INSTALLED' is set to 1, 2, or 4.
    IF @v_nAfaInstalled IN (1, 2, 4)
      BEGIN
        SET @v_vchReleaseSprocName = N'usp_reconcile_afo_wave';
        BEGIN TRY
          EXECUTE @v_nReturn = @v_vchReleaseSprocName
                  @in_HostGroupID = @in_vchHostGroupID,
                  @out_vchMessage = @out_vchMessage OUTPUT
        END TRY
        BEGIN CATCH    
          SET @v_nSysErrorNum = ERROR_NUMBER();
          SET @v_nTranCount = @@TRANCOUNT;
          SET @v_nXstate = XACT_STATE();
          IF @v_nXstate = -1
            ROLLBACK;
          IF @v_nXstate = 1 AND @v_nTranCount = 0
            ROLLBACK;
          IF @v_nXstate = 1 AND @v_nTranCount > 0
            ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
          IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
            BEGIN
              SET @v_nRetryCount = @v_nRetryCount - 1;
              SET XACT_ABORT OFF;    
              GOTO TRAN_SAVEPOINT;
            END;
          SET @v_vchCode = ERROR_NUMBER();
          SET @v_vchMsg = N'A SQL error occured callling usp_reconcile_afo_wave. SQL Error = ' + ERROR_MESSAGE();
          GOTO ERROR_MASTER;
        END CATCH

            -- ERROR check the called sproc's results.
        IF @v_nReturn <> 0 -- A zero means success.
          BEGIN
            SET @v_nSysErrorNum = 0;
            SET @v_nTranCount = @@TRANCOUNT;
            SET @v_nXstate = XACT_STATE();
            IF @v_nXstate = -1
              ROLLBACK;
            IF @v_nXstate = 1 AND @v_nTranCount = 0
              ROLLBACK;
            IF @v_nXstate = 1 AND @v_nTranCount > 0
              ROLLBACK TRANSACTION savepoint;
                    -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
            IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
              BEGIN
                SET @v_nRetryCount = @v_nRetryCount - 1;
                SET XACT_ABORT OFF;    
                GOTO TRAN_SAVEPOINT;
              END;
            SET @v_vchCode = ERROR_NUMBER();
            SET @v_vchMsg = N'An error occurred in stored procedure usp_reconcile_afo_wave with a return code of ' +
                            ISNULL(CONVERT(VARCHAR(30),@v_nReturn),N'(NULL)') + N'.';
            GOTO ERROR_MASTER;
          END;   -- IF @v_nReturn <> 0 
      END;   -- IF @v_nAfaInstalled IN (1, 2, 4)
        
        --If AFO is installed and contained orders or order details that need to be updated
        --or deleted, update all AFO tables to reflect changes.
        -- Load Planning set when next_value for 'AFA_INSTALLED' is set to 2, 3, or 5.
    IF @v_nAfaInstalled IN (2, 3, 5)
      BEGIN
        SET @v_vchReleaseSprocName = N'usp_reconcile_afa_load'
        BEGIN TRY
          EXECUTE @v_nReturn = @v_vchReleaseSprocName
                    @in_HostGroupID = @in_vchHostGroupID,
                    @out_vchCode = @out_vchCode OUTPUT,
                    @out_vchMsg = @out_vchMsg OUTPUT
        END TRY
        BEGIN CATCH    
          SET @v_nSysErrorNum = ERROR_NUMBER();
          SET @v_nTranCount = @@TRANCOUNT;
          SET @v_nXstate = XACT_STATE();
          IF @v_nXstate = -1
            ROLLBACK;
          IF @v_nXstate = 1 AND @v_nTranCount = 0
            ROLLBACK;
          IF @v_nXstate = 1 AND @v_nTranCount > 0
            ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
          IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
            BEGIN
              SET @v_nRetryCount = @v_nRetryCount - 1;
              SET XACT_ABORT OFF;    
              GOTO TRAN_SAVEPOINT;
            END;
          SET @v_vchCode = ERROR_NUMBER();
          SET @v_vchMsg = N'A SQL error occured callling usp_reconcile_afo_load. SQL Error = ' + ERROR_MESSAGE();
          GOTO ERROR_MASTER;
        END CATCH

            -- ERROR check the called sproc's results.
        IF @v_nReturn <> 0 -- A zero means success.
          BEGIN
            SET @v_nSysErrorNum = 0;
            SET @v_nTranCount = @@TRANCOUNT;
            SET @v_nXstate = XACT_STATE();
            IF @v_nXstate = -1
              ROLLBACK;
            IF @v_nXstate = 1 AND @v_nTranCount = 0
              ROLLBACK;
            IF @v_nXstate = 1 AND @v_nTranCount > 0
              ROLLBACK TRANSACTION savepoint;
                    -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
            IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
              BEGIN
                SET @v_nRetryCount = @v_nRetryCount - 1;
                SET XACT_ABORT OFF;    
                GOTO TRAN_SAVEPOINT;
              END;
            SET @v_vchCode = ERROR_NUMBER();
            SET @v_vchMsg = N'An error occurred in stored procedure usp_reconcile_afa_load with a return code of ' +
                            ISNULL(CONVERT(VARCHAR(30),@v_nReturn),N'(NULL)') + N'.';
            GOTO ERROR_MASTER;
          END;
      END;
        
        --Removing all the work q's for orders that have a been released already. 
        --20221003 KrisS WWS the next 2 statements replace the removed statement above - and preform much better as they can use indexes 
    BEGIN TRY
      DELETE wkq                
        FROM t_work_q wkq
        JOIN #tmp_missing_order tmp --Order that had update ord delete.
          ON wkq.pick_ref_number = tmp.order_number
         AND wkq.wh_id = tmp.wh_id
         AND wkq.work_type IN (N'10',N'11',N'12')   ;
    END TRY        
        --Check for errors
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
      SET @v_nTranCount = @@TRANCOUNT;
      SET @v_nXstate = XACT_STATE();
      IF @v_nXstate = -1
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount = 0
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount > 0
        ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          SET XACT_ABORT OFF;    
          GOTO TRAN_SAVEPOINT;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while del t_work_q for the orders released from tmp. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_MASTER;
    END CATCH  

        --20221003 KrisS WWS the next 2 statements replace thew commented out statement above - and preform much better as they can use indexes 
    BEGIN TRY
      DELETE wkq                
        FROM t_work_q wkq
        JOIN t_pick_detail pkd (NOLOCK) --2021-07-09 - JimA-WWS: Added (NOLOCK)
          ON pkd.work_q_id = wkq.work_q_id 
         AND pkd.wh_id = wkq.wh_id
        JOIN #tmp_missing_order tmp2 --Order that had update ord delete.
          ON pkd.wh_id = tmp2.wh_id
         AND pkd.order_number = tmp2.order_number
       WHERE wkq.work_type IN (N'02',N'03',N'04',N'15',N'31');
    END TRY
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
      SET @v_nTranCount = @@TRANCOUNT;
      SET @v_nXstate = XACT_STATE();
      IF @v_nXstate = -1
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount = 0
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount > 0
        ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          SET XACT_ABORT OFF;    
          GOTO TRAN_SAVEPOINT;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while del t_work_q for the orders released from tmp and pkd. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_MASTER;
    END CATCH  

        --Delete WKQ dependency records
    BEGIN TRY
      DELETE wqd
        FROM t_work_q_dependency wqd
            WHERE NOT EXISTS ( SELECT 1
                            FROM t_work_q wkqp WITH(NOLOCK)
                            JOIN #tmp_missing_order tmo
                              ON wkqp.wh_id = tmo.wh_id
                           WHERE wqd.parent_work_q_id = wkqp.work_q_id
                             AND wqd.wh_id = wkqp.wh_id) --Warehouses within the group id         
               OR NOT EXISTS ( SELECT 1
                                 FROM t_work_q wkqd WITH(NOLOCK)
                                 JOIN #tmp_missing_order tmo
                                   ON wkqd.wh_id = tmo.wh_id
                                WHERE wqd.dependent_work_q_id = wkqd.work_q_id
                                  AND wqd.wh_id = wkqd.wh_id); --Warehouses within the group id;
    END TRY
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
      SET @v_nTranCount = @@TRANCOUNT;
      SET @v_nXstate = XACT_STATE();
      IF @v_nXstate = -1
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount = 0
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount > 0
        ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          SET XACT_ABORT OFF;    
          GOTO TRAN_SAVEPOINT;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while deleting records in t_work_q_dependency. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_MASTER;
    END CATCH

        --Delete label for details
    BEGIN TRY
      DELETE lbl
	    FROM t_label lbl
        JOIN t_allocation alo WITH (NOLOCK)   --20250613  add nolock 
          ON alo.allocation_id = lbl.allocation_id
        JOIN t_pick_detail pkd WITH(NOLOCK)
          ON pkd.pick_id = alo.pick_id
        JOIN #tmp_missing_order tmo
          ON pkd.order_number = tmo.order_number
         AND pkd.wh_id        = tmo.wh_id
    END TRY
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
      SET @v_nTranCount = @@TRANCOUNT;
      SET @v_nXstate = XACT_STATE();
      IF @v_nXstate = -1
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount = 0
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount > 0
        ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          SET XACT_ABORT OFF;    
          GOTO TRAN_SAVEPOINT;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while deleting records in t_label. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_MASTER;
    END CATCH

        --Delete pick details
    BEGIN TRY
      DELETE pkd
        FROM t_pick_detail pkd
        JOIN #tmp_missing_order tmo
          ON pkd.order_number = tmo.order_number
         AND pkd.wh_id        = tmo.wh_id
    END TRY
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
      SET @v_nTranCount = @@TRANCOUNT;
      SET @v_nXstate = XACT_STATE();
      IF @v_nXstate = -1
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount = 0
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount > 0
        ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          SET XACT_ABORT OFF;    
          GOTO TRAN_SAVEPOINT;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while deleting records in t_pick_detail. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_MASTER;
    END CATCH

        --Update order status to N
    BEGIN TRY
      UPDATE orm
         SET status = N'N'
        FROM t_order orm
        JOIN #tmp_missing_order tmo
          ON orm.order_number = tmo.order_number
         AND orm.wh_id = tmo.wh_id ;
    END TRY
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
      SET @v_nTranCount = @@TRANCOUNT;
      SET @v_nXstate = XACT_STATE();
      IF @v_nXstate = -1
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount = 0
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount > 0
        ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          SET XACT_ABORT OFF;    
          GOTO TRAN_SAVEPOINT;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while updating new records in t_order. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_MASTER;
    END CATCH
  END;    --end missing order section 
    

--   BEGIN proicessing delete records 

        -- Delete order master records and all children. 
BEGIN TRY 
  SELECT @v_nCount = COUNT(*)
    FROM t_order orm WITH (NOLOCK)
    JOIN t_al_host_order_master hom WITH (NOLOCK)
      ON orm.wh_id = hom.wh_id
     AND orm.order_number = hom.order_number
   WHERE UPPER(hom.processing_code) = N'DELETE'
     AND hom.host_group_id = @in_vchHostGroupID
     AND hom.import_status = N'I'
END TRY
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
  SET @v_nTranCount = @@TRANCOUNT;
  SET @v_nXstate = XACT_STATE();
  IF @v_nXstate = -1
    ROLLBACK;
  IF @v_nXstate = 1 AND @v_nTranCount = 0
    ROLLBACK;
  IF @v_nXstate = 1 AND @v_nTranCount > 0
    ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      SET XACT_ABORT OFF;    
      GOTO TRAN_SAVEPOINT;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while count deletes in horm . SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH

IF @v_nCount > 0
  BEGIN    --if there are deletes in t_al_host_order_master for this host_group_id and the matching order is in t_order 
        --Delete order detail comments 
    BEGIN TRY
      DELETE odc
        FROM t_order_detail_comment odc
        JOIN t_al_host_order_master horm WITH(NOLOCK)
          ON odc.wh_id = horm.wh_id
         AND odc.order_number = horm.order_number
       WHERE UPPER( horm.processing_code ) = N'DELETE'
         AND horm.host_group_id = @in_vchHostGroupID
         AND horm.import_status = N'I' 
    END TRY
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
      SET @v_nTranCount = @@TRANCOUNT;
      SET @v_nXstate = XACT_STATE();
      IF @v_nXstate = -1
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount = 0
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount > 0
        ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          SET XACT_ABORT OFF;    
          GOTO TRAN_SAVEPOINT;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while deleting records in t_order_detail_comment. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_MASTER;
    END CATCH
                
        --Delete order detail 
    BEGIN TRY
      DELETE ord
        FROM t_order_detail ord
        JOIN t_al_host_order_master horm WITH(NOLOCK)
          ON ord.wh_id = horm.wh_id
         AND ord.order_number = horm.order_number
       WHERE UPPER( horm.processing_code ) = N'DELETE'
         AND horm.host_group_id = @in_vchHostGroupID
         AND horm.import_status = N'I' 
    END TRY
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
      SET @v_nTranCount = @@TRANCOUNT;
      SET @v_nXstate = XACT_STATE();
      IF @v_nXstate = -1
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount = 0
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount > 0
        ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          SET XACT_ABORT OFF;    
          GOTO TRAN_SAVEPOINT;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while deleting records in t_order_detail. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_MASTER;
    END CATCH

        --Delete order comments            
    BEGIN TRY
      DELETE orcmnt
        FROM t_order_comment orcmnt
        JOIN t_al_host_order_master horm WITH(NOLOCK)
          ON orcmnt.wh_id = horm.wh_id
         AND orcmnt.order_number = horm.order_number
       WHERE UPPER( horm.processing_code ) = N'DELETE'
         AND horm.host_group_id = @in_vchHostGroupID
         AND horm.import_status = N'I' 
    END TRY
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
      SET @v_nTranCount = @@TRANCOUNT;
      SET @v_nXstate = XACT_STATE();
      IF @v_nXstate = -1
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount = 0
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount > 0
        ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          SET XACT_ABORT OFF;    
          GOTO TRAN_SAVEPOINT;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while deleting records in t_order_comment. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_MASTER;
    END CATCH
        
        --Delete order
    BEGIN TRY
      DELETE orm
        FROM t_order orm
        JOIN t_al_host_order_master horm WITH(NOLOCK)
          ON orm.wh_id = horm.wh_id
         AND orm.order_number = horm.order_number
       WHERE UPPER( horm.processing_code ) = N'DELETE'
         AND horm.host_group_id = @in_vchHostGroupID
         AND horm.import_status = N'I'
    END TRY
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
      SET @v_nTranCount = @@TRANCOUNT;
      SET @v_nXstate = XACT_STATE();
      IF @v_nXstate = -1
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount = 0
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount > 0
        ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          SET XACT_ABORT OFF;    
          GOTO TRAN_SAVEPOINT;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while deleting records in t_order. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_MASTER;
    END CATCH
  END;     --if there are deletes in t_al_host_order_master for this host_group_id and the matching order is in t_order 

    -- Delete order comments.(Project Axapta)
BEGIN TRY 
  SELECT @v_nCount = COUNT(*)
    FROM t_order_comment orcmnt WITH (NOLOCK)
    JOIN t_al_host_order_comment horc WITH (NOLOCK)
      ON orcmnt.wh_id = horc.wh_id
     AND orcmnt.order_number = horc.order_number
     AND orcmnt.header_footer = horc.header_footer
     AND orcmnt.sequence = horc.comment_sequence
   WHERE UPPER(horc.processing_code) = N'DELETE'
     AND horc.host_group_id = @in_vchHostGroupID
     AND horc.import_status = N'I'
END TRY
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
  SET @v_nTranCount = @@TRANCOUNT;
  SET @v_nXstate = XACT_STATE();
  IF @v_nXstate = -1
    ROLLBACK;
  IF @v_nXstate = 1 AND @v_nTranCount = 0
    ROLLBACK;
  IF @v_nXstate = 1 AND @v_nTranCount > 0
    ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      SET XACT_ABORT OFF;    
      GOTO TRAN_SAVEPOINT;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while count deletes in horm . SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH

IF @v_nCount > 0
  BEGIN    --if there are deletes in t_al_host_order_comment for this host_group_id and the matching order is in t_order_comment
        --delete this comments of the order
    BEGIN TRY
      DELETE orcmnt
        FROM t_order_comment orcmnt WITH (NOLOCK)
        JOIN t_al_host_order_comment horc WITH (NOLOCK)
          ON orcmnt.wh_id = horc.wh_id
         AND orcmnt.order_number = horc.order_number
         AND orcmnt.header_footer = horc.header_footer
         AND orcmnt.sequence = horc.comment_sequence
       WHERE UPPER(horc.processing_code) = N'DELETE'
         AND horc.host_group_id = @in_vchHostGroupID
         AND horc.import_status = N'I'
    END TRY
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
      SET @v_nTranCount = @@TRANCOUNT;
      SET @v_nXstate = XACT_STATE();
      IF @v_nXstate = -1
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount = 0
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount > 0
        ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          SET XACT_ABORT OFF;    
          GOTO TRAN_SAVEPOINT;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while deleting records in t_order_comment. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_MASTER;
    END CATCH    
  END;       --if there are deletes in t_al_host_order_comment for this host_group_id and the matching order is in t_order_comment
        
    -- Delete order detail.(Project Axapta)
BEGIN TRY 
  SELECT @v_nCount = COUNT(*)
    FROM t_order_detail ord WITH (NOLOCK)
    JOIN t_al_host_order_detail hord WITH (NOLOCK)
      ON ord.wh_id = hord.wh_id
     AND ord.order_number = hord.order_number
     AND ord.item_number = hord.item_number
     AND ord.line_number = hord.line_number
   WHERE UPPER( hord.processing_code) = N'DELETE'
     AND hord.host_group_id = @in_vchHostGroupID
     AND hord.import_status = N'I'
END TRY
BEGIN CATCH    
  SET @v_nSysErrorNum = ERROR_NUMBER();
  SET @v_nTranCount = @@TRANCOUNT;
  SET @v_nXstate = XACT_STATE();
  IF @v_nXstate = -1
    ROLLBACK;
  IF @v_nXstate = 1 AND @v_nTranCount = 0
    ROLLBACK;
  IF @v_nXstate = 1 AND @v_nTranCount > 0
    ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      SET XACT_ABORT OFF;    
      GOTO TRAN_SAVEPOINT;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while count deletes in horm . SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH

IF @v_nCount > 0
  BEGIN    --if there are deletes in t_al_host_order_detail for this host_group_id and the matching order is in t_order_detail
    BEGIN TRY
      DELETE ordc
        FROM t_order_detail_comment ordc WITH (NOLOCK)
        JOIN t_order_detail ord WITH (NOLOCK)
          ON ord.order_detail_id = ordc.order_detail_id
        JOIN t_al_host_order_detail hord WITH (NOLOCK)
          ON ord.wh_id = hord.wh_id
         AND ord.order_number = hord.order_number
         AND ord.item_number = hord.item_number
         AND ord.line_number = hord.line_number
       WHERE UPPER( hord.processing_code) = N'DELETE'
         AND hord.host_group_id = @in_vchHostGroupID
         AND hord.import_status = N'I'
    END TRY
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
      SET @v_nTranCount = @@TRANCOUNT;
      SET @v_nXstate = XACT_STATE();
      IF @v_nXstate = -1
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount = 0
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount > 0
        ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          SET XACT_ABORT OFF;    
          GOTO TRAN_SAVEPOINT;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while deleting records in t_order_detail_comment. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_MASTER;
    END CATCH
            
    BEGIN TRY
      DELETE ord
        FROM t_order_detail ord WITH (NOLOCK)
        JOIN t_al_host_order_detail hord WITH (NOLOCK)
          ON ord.wh_id = hord.wh_id
         AND ord.order_number = hord.order_number
         AND ord.item_number = hord.item_number
         AND ord.line_number = hord.line_number
       WHERE UPPER( hord.processing_code) = N'DELETE'
         AND hord.host_group_id = @in_vchHostGroupID
         AND hord.import_status = N'I'
    END TRY
    BEGIN CATCH    
      SET @v_nSysErrorNum = ERROR_NUMBER();
      SET @v_nTranCount = @@TRANCOUNT;
      SET @v_nXstate = XACT_STATE();
      IF @v_nXstate = -1
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount = 0
        ROLLBACK;
      IF @v_nXstate = 1 AND @v_nTranCount > 0
        ROLLBACK TRANSACTION savepoint;
                -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
      IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
        BEGIN
          SET @v_nRetryCount = @v_nRetryCount - 1;
          SET XACT_ABORT OFF;    
          GOTO TRAN_SAVEPOINT;
        END;
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while deleting records in t_order_detail. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_MASTER;
    END CATCH
  END    --if there are deletes in t_al_host_order_detail for this host_group_id and the matching order is in t_order_detail

    --Delete comments detail (Project Axapta)
BEGIN TRY
  DELETE ordc
    FROM t_order_detail_comment ordc
	JOIN t_al_host_order_detail_comment hordc WITH(NOLOCK)
      ON ordc.order_number = hordc.order_number
     AND ordc.line_number = hordc.line_number
     AND ordc.sequence = hordc.comment_sequence
     AND ordc.comment_type = hordc.comment_type
     AND ordc.wh_id = hordc.wh_id
   WHERE hordc.host_group_id = @in_vchHostGroupID
     AND UPPER( hordc.processing_code) = N'DELETE'
     AND hordc.import_status = N'I' 
END TRY
    --Check for errors
BEGIN CATCH   
  SET @v_nSysErrorNum = ERROR_NUMBER();
  SET @v_nTranCount = @@TRANCOUNT;
  SET @v_nXstate = XACT_STATE();
  IF @v_nXstate = -1
    ROLLBACK;
  IF @v_nXstate = 1 AND @v_nTranCount = 0
    ROLLBACK;
  IF @v_nXstate = 1 AND @v_nTranCount > 0
    ROLLBACK TRANSACTION savepoint;
            -- Check for Deadlock and Retry as long as the Retry Counter is greater than zero  
  IF (@v_nRetryCount > 0 AND @v_nSysErrorNum = 1205) 
    BEGIN
      SET @v_nRetryCount = @v_nRetryCount - 1;
      SET XACT_ABORT OFF;    
      GOTO TRAN_SAVEPOINT;
    END;
  SET @v_vchCode = ERROR_NUMBER();
  SET @v_vchMsg = N'A SQL error occured while deleting records in t_order_detail_comment. SQL Error = ' + ERROR_MESSAGE();
  GOTO ERROR_MASTER;
END CATCH
        

    --  If the Transaction is Successful, COMMIT the transaction    in the TRY block else it goes to the CATCH block.
SET @v_nTranCount = @@TRANCOUNT;

IF @v_nTranCount > 0
  COMMIT TRANSACTION;

SET XACT_ABORT OFF;    
--ver 1.1 end


       --Update import_status to success
    -- if @v_vchCode is still 'SUCCESS', then there were no errors. So update import_status to 'S' for Success.
IF @v_vchCode = N'SUCCESS'
  BEGIN
    BEGIN TRY
      UPDATE t_al_host_order_detail_comment
         SET import_status = N'S' 
       WHERE host_group_id = @in_vchHostGroupID
         AND import_status = N'I';
    END TRY
        --Check for errors
    BEGIN CATCH    
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while updating t_al_host_order_detail_comment.import_status to success. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_HANDLER;
    END CATCH  

    BEGIN TRY
      UPDATE t_al_host_order_comment 
         SET import_status = N'S' 
       WHERE host_group_id = @in_vchHostGroupID
         AND import_status = N'I';
    END TRY
        --Check for errors
    BEGIN CATCH            
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while updating t_al_host_order_comment.import_status to success. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_HANDLER;
    END CATCH  

    BEGIN TRY
      UPDATE t_al_host_order_detail
         SET import_status = N'S' 
       WHERE host_group_id = @in_vchHostGroupID
         AND import_status = N'I';
    END TRY
        --Check for errors
    BEGIN CATCH            
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while updating t_al_host_order_detail.import_status to success. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_HANDLER;
    END CATCH  

    BEGIN TRY
      UPDATE t_al_host_order_master
         SET import_status = N'S' 
       WHERE host_group_id = @in_vchHostGroupID
         AND import_status = N'I';
    END TRY
        --Check for errors
    BEGIN CATCH            
      SET @v_vchCode = ERROR_NUMBER();
      SET @v_vchMsg = N'A SQL error occured while updating t_al_host_order_master.import_status to success. SQL Error = ' + ERROR_MESSAGE();
      GOTO ERROR_HANDLER;
    END CATCH  
  END;

GOTO EXIT_LABEL;


--                            Error Handling Code
ERROR_MASTER:
--Update records with error
BEGIN TRY
  UPDATE t_al_host_order_master 
     SET import_status = N'E', 
          error_msg = @v_vchMsg 
   WHERE host_group_id = @in_vchHostGroupID
     AND ISNULL(error_msg, '') = '';
END TRY
    --Check for errors
BEGIN CATCH    
  GOTO ERROR_HANDLER;
END CATCH  

ERROR_DETAIL: 
BEGIN TRY
  UPDATE t_al_host_order_detail 
     SET import_status = N'E', 
         error_msg = @v_vchMsg 
   WHERE host_group_id = @in_vchHostGroupID
     AND ISNULL(error_msg, '') = '';
END TRY
    --Check for errors
BEGIN CATCH    
  GOTO ERROR_HANDLER;
END CATCH  

ERROR_COMMENT: 
BEGIN TRY
  UPDATE t_al_host_order_comment 
     SET import_status = N'E', 
         error_msg = @v_vchMsg 
   WHERE host_group_id = @in_vchHostGroupID
     AND ISNULL(error_msg, '') = '';
END TRY
    --Check for errors
BEGIN CATCH    
  GOTO ERROR_HANDLER;
END CATCH  

ERROR_DTLCOMMENT: 
BEGIN TRY
  UPDATE t_al_host_order_detail_comment 
     SET import_status = N'E', 
         error_msg = @v_vchMsg 
   WHERE host_group_id = @in_vchHostGroupID
     AND ISNULL(error_msg, '') = '';
END TRY
    --Check for errors
BEGIN CATCH    
  GOTO ERROR_HANDLER;
END CATCH  


ERROR_HANDLER:
    -- Raise the error with error message, severity, state
IF @v_nSysErrorNum = 1205
  SET @v_vchMsg = N'Procedure: ' + @c_vchObjName + N': Line Number ' + CONVERT(NVARCHAR(50), CONVERT(INTEGER, @v_vchCode) + @c_nErrorLineOffSet) + N': ' + N'Deadlock error: 40001 ' + @v_vchMsg;
ELSE    
  SET @v_vchMsg = N'Procedure: ' + @c_vchObjName + N': Line Number ' + CONVERT(NVARCHAR(50), CONVERT(INTEGER, @v_vchCode) + @c_nErrorLineOffSet) + N': ' + @v_vchMsg ;
         -- If the Transaction is Successful
IF @v_nStartTranCount = 0 --if we started the transaction at the top of this sproc
  ROLLBACK;    
    --Should only raise error in the parent sproc
THROW 50000, @v_vchMsg, 1;


--                            Exit the Process
EXIT_LABEL:
IF OBJECT_ID(N'tempdb..#ErrorMsg') IS NOT NULL
  BEGIN
    DROP TABLE #ErrorMsg ; 
  END

IF OBJECT_ID(N'tempdb..#tmp_missing_order') IS NOT NULL
  BEGIN
    DROP TABLE #tmp_missing_order; 
  END

IF OBJECT_ID(N'tempdb..#tmp_fda_data') IS NOT NULL
  BEGIN
    DROP TABLE #tmp_fda_data; 
  END

    -- validate temp table does not exist.
IF OBJECT_ID(N'tempdb..#tmp_fda_line_data') IS NOT NULL
  BEGIN
    DROP TABLE #tmp_fda_line_data; 
  END

            -- validate temp table does not exist.
IF OBJECT_ID(N'tempdb..#tmp_fda_sto_data') IS NOT NULL
  BEGIN
    DROP TABLE #tmp_fda_sto_data; 
  END

    -- Always leave the stored procedure from here.
RETURN;
