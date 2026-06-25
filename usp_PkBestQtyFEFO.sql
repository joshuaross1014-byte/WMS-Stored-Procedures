
CREATE PROCEDURE [dbo].[usp_PkBestQtyFEFO]
   @in_vchWarehouseID				NVARCHAR(10)
  ,@in_vchItemNumber				NVARCHAR(50)
  ,@in_nStoredAttributeID			NVARCHAR(30)
  ,@in_nQuantity					INT
  ,@in_vchPickType					NVARCHAR(2)
 -- ,@in_vchLotNumber					NVARCHAR(30)
  ,@in_vchLotNumber					NVARCHAR(36)
  ,@in_vchHeldCode					NVARCHAR(30)
  ,@out_vchLocationID				NVARCHAR(50) OUTPUT
  ,@out_vchPickArea					NVARCHAR(20) OUTPUT
  ,@out_vchPickFlow					NVARCHAR(10) OUTPUT
  ,@out_nQuantityAvailable			FLOAT        OUTPUT
  ,@out_vchWorkType					NVARCHAR(10) OUTPUT
  --,@out_vchLotNumber				NVARCHAR(30) OUTPUT
  ,@out_vchLotNumber				NVARCHAR(36) OUTPUT
  ,@out_nStoredAttributeID			BIGINT	   OUTPUT
  ,@in_debug						INT = 0

AS
-- *******************************************************************************
--      Copyright HighJump.  All Rights Reserved.  HighJump is a trademark of HighJump Software Inc.
--      For a complete copyright notice, see "HighJump Advantage Application Database Installation Guide".
-- ********************************************************************************
--
--  The purpose of this stored procedure is to maintain FEFO within Efficient Pick
--
--
--  Notes:
--  In short, when each sproc called, a list of rules are built in a temporary RuleSet table
--  for each item, based on the itu.pick_put_id field.  Each rule, executes another
--  sproc which finds a location (and sometimes additional information) and returns to the parent
--  sproc which updates the appropriate field.
--
--
--  Output:
--
--  Target:
--	    SQL Server
--
-- ********************************************************************************

IF @in_debug > 0
BEGIN
	SELECT
		 @in_vchWarehouseID		 AS [@in_vchWarehouseID]
		,@in_vchItemNumber		 AS [@in_vchItemNumber]
		,@in_nStoredAttributeID	 AS [@in_nStoredAttributeID]
		,@in_nQuantity			 AS [@in_nQuantity]
		,@in_vchPickType		 AS [@in_vchPickType]
		,@in_vchLotNumber		 AS [@in_vchLotNumber]
		,@in_vchHeldCode		 AS [@in_vchHeldCode]
END

DECLARE
	@c_vchLocTypes	    NVARCHAR(30),
	@c_nStorageType    INT;

DECLARE @soonest_expiration	DATETIME		--JR 20250915

-- Set Constants
SET @c_nStorageType = 0;

SET NOCOUNT ON;

-- Check the type of PKD. Either it's a 'PP'(Planned Pick), then include X and P type locations,
-- otherwise assume, for now, it's an 'RP' (Replenishments), where X and P shouldn't be considered
-- locations to pick from. (X = Crossdock and P = Forward Pick)
IF @in_vchPickType = N'PP'
    SET @c_vchLocTypes = N'XPASMI';
ELSE SET @c_vchLocTypes = N'ASMI';

--JR 20251210 If Serial Control, ignore this pick rule
IF (SELECT serial_control
	FROM t_item_master WITH (NOLOCK)
	WHERE wh_id = @in_vchWarehouseID
		AND item_number = @in_vchItemNumber) = 'F'
BEGIN
	GOTO EXIT_LABEL
END

IF @in_nStoredAttributeID IS NULL
BEGIN

	--JR 20250915 If expiration control, grab earliest expiration in pickable location
	IF (SELECT expiration_date_control
		FROM t_item_master itm WITH (NOLOCK)
		WHERE wh_id = @in_vchWarehouseID
			AND item_number = @in_vchItemNumber) = 'Y'
	BEGIN
		SELECT TOP 1 @soonest_expiration = inv.expiration_date, @in_vchLotNumber = inv.lot_number
		   FROM (
				 SELECT loc.location_id, loc.pick_area, RIGHT( N'000' + RTRIM(ISNULL(loc.picking_flow,N'0')), 3 ) AS picking_flow,
						   SUM(sto.actual_qty - sto.unavailable_qty) AS qty, loc.type, loc.user_count, sto.expiration_date AS expiration_date, pka.work_type,
						   sto.lot_number, sto.stored_attribute_id
				 FROM t_stored_item sto  WITH (NOLOCK)
				 INNER JOIN t_location loc  WITH (NOLOCK)
					ON loc.wh_id = sto.wh_id
					AND loc.location_id = sto.location_id
				 INNER JOIN t_pick_area pka  WITH (NOLOCK)
					ON pka.wh_id = loc.wh_id
					AND pka.pick_area = loc.pick_area
				 WHERE sto.wh_id = @in_vchWarehouseID
					AND sto.item_number = @in_vchItemNumber
					AND (sto.lot_number = @in_vchLotNumber OR @in_vchLotNumber IS NULL)
					AND CHARINDEX(loc.type,@c_vchLocTypes) > 0
					AND loc.status <> N'I'
					AND (sto.actual_qty - sto.unavailable_qty) > 0
					AND sto.type = @c_nStorageType
					AND sto.status = N'A'
				 GROUP BY loc.location_id, loc.pick_area, loc.picking_flow, loc.type, loc.user_count, pka.work_type, sto.lot_number, sto.expiration_date, sto.stored_attribute_id
			  ) inv
			  LEFT OUTER JOIN
			  (
				 SELECT alloc.pick_location, alloc.lot_number, alloc.stored_attribute_id, SUM(alloc.quantity) AS qty
				 FROM t_allocation alloc WITH (NOLOCK)
				 WHERE alloc.wh_id = @in_vchWarehouseID
					AND alloc.item_number = @in_vchItemNumber
				 GROUP BY alloc.pick_location, alloc.lot_number, alloc.stored_attribute_id
			  ) alo
			  ON inv.location_id = alo.pick_location
			  AND ISNULL(inv.lot_number, N'-1') = ISNULL(alo.lot_number, N'-1')
			  AND ISNULL(inv.stored_attribute_id, N'-1') = ISNULL(alo.stored_attribute_id, N'-1')
			  WHERE 1=1
				AND (inv.qty - ISNULL(alo.qty,0)) > 0 --@in_nQuantity
		ORDER BY inv.expiration_date, CHARINDEX( inv.type, @c_vchLocTypes), inv.user_count, inv.picking_flow, inv.location_id;
	END

	IF @in_debug > 0
	BEGIN
		SELECT @soonest_expiration
	END

	SELECT TOP 1 @out_vchLocationID = inv.location_id, @out_vchPickArea = inv.pick_area, @out_vchPickFlow = inv.picking_flow,
				@out_nQuantityAvailable = inv.qty - ISNULL(alo.qty,0), @out_vchWorkType = inv.work_type,
				@out_vchLotNumber = inv.lot_number, @out_nStoredAttributeID = inv.stored_attribute_id
	   FROM (
			 SELECT loc.location_id, loc.pick_area, RIGHT( N'000' + RTRIM(ISNULL(loc.picking_flow,N'0')), 3 ) AS picking_flow,
					   SUM(sto.actual_qty - sto.unavailable_qty) AS qty, loc.type, loc.user_count, sto.expiration_date AS expiration_date, pka.work_type,
					   sto.lot_number, sto.stored_attribute_id
			 FROM t_stored_item sto  WITH (NOLOCK)
			 INNER JOIN t_location loc  WITH (NOLOCK)
				ON loc.wh_id = sto.wh_id
				AND loc.location_id = sto.location_id
			 INNER JOIN t_pick_area pka  WITH (NOLOCK)
				ON pka.wh_id = loc.wh_id
				AND pka.pick_area = loc.pick_area
			 WHERE sto.wh_id = @in_vchWarehouseID
				AND sto.item_number = @in_vchItemNumber
				AND (sto.lot_number = @in_vchLotNumber OR @in_vchLotNumber IS NULL)
				AND CHARINDEX(loc.type,@c_vchLocTypes) > 0
				AND loc.status <> N'I'
				AND (sto.actual_qty - sto.unavailable_qty) > 0
				AND sto.type = @c_nStorageType
				AND sto.status = N'A'
			 GROUP BY loc.location_id, loc.pick_area, loc.picking_flow, loc.type, loc.user_count, pka.work_type, sto.lot_number, sto.expiration_date, sto.stored_attribute_id
		  ) inv
		  LEFT OUTER JOIN
		  (
			 SELECT alloc.pick_location, alloc.lot_number, alloc.stored_attribute_id, SUM(alloc.quantity) AS qty
			 FROM t_allocation alloc WITH (NOLOCK)
			 WHERE alloc.wh_id = @in_vchWarehouseID
				AND alloc.item_number = @in_vchItemNumber
			 GROUP BY alloc.pick_location, alloc.lot_number, alloc.stored_attribute_id
		  ) alo
		  ON inv.location_id = alo.pick_location
		  AND ISNULL(inv.lot_number, N'-1') = ISNULL(alo.lot_number, N'-1')
		  AND ISNULL(inv.stored_attribute_id, N'-1') = ISNULL(alo.stored_attribute_id, N'-1')
		  WHERE 1=1
			AND (inv.qty - ISNULL(alo.qty,0)) >= @in_nQuantity	--Get location that fulfills pick first
			AND (inv.qty - ISNULL(alo.qty,0)) > 0
			AND (@soonest_expiration IS NULL OR inv.expiration_date = @soonest_expiration)	--JR 20250915 If expiration set, only grab for soonest expiration
    ORDER BY SUBSTRING(location_id,LEN(location_id)-1,1) ASC,	--JR 20260316 - Prefer lower levels to pick first
		(inv.qty - ISNULL(alo.qty,0)) ASC, --Grab least quantity first
		CHARINDEX( inv.type, @c_vchLocTypes), inv.user_count, inv.expiration_date, inv.picking_flow, inv.location_id;

	IF ISNULL(@out_vchLocationID,'') = ''
	BEGIN

		--JR 20250915 - If none with > quantity, get less than needed but greatest avail
			SELECT TOP 1 @out_vchLocationID = inv.location_id, @out_vchPickArea = inv.pick_area, @out_vchPickFlow = inv.picking_flow,
					@out_nQuantityAvailable = inv.qty - ISNULL(alo.qty,0), @out_vchWorkType = inv.work_type,
					@out_vchLotNumber = inv.lot_number, @out_nStoredAttributeID = inv.stored_attribute_id
		   FROM (
				 SELECT loc.location_id, loc.pick_area, RIGHT( N'000' + RTRIM(ISNULL(loc.picking_flow,N'0')), 3 ) AS picking_flow,
						   SUM(sto.actual_qty - sto.unavailable_qty) AS qty, loc.type, loc.user_count, sto.expiration_date AS expiration_date, pka.work_type,
						   sto.lot_number, sto.stored_attribute_id
				 FROM t_stored_item sto  WITH (NOLOCK)
				 INNER JOIN t_location loc  WITH (NOLOCK)
					ON loc.wh_id = sto.wh_id
					AND loc.location_id = sto.location_id
				 INNER JOIN t_pick_area pka  WITH (NOLOCK)
					ON pka.wh_id = loc.wh_id
					AND pka.pick_area = loc.pick_area
				 WHERE sto.wh_id = @in_vchWarehouseID
					AND sto.item_number = @in_vchItemNumber
					AND (sto.lot_number = @in_vchLotNumber OR @in_vchLotNumber IS NULL)
					AND CHARINDEX(loc.type,@c_vchLocTypes) > 0
					AND loc.status <> N'I'
					AND (sto.actual_qty - sto.unavailable_qty) > 0
					AND sto.type = @c_nStorageType
					AND sto.status = N'A'
				 GROUP BY loc.location_id, loc.pick_area, loc.picking_flow, loc.type, loc.user_count, pka.work_type, sto.lot_number, sto.expiration_date, sto.stored_attribute_id
			  ) inv
			  LEFT OUTER JOIN
			  (
				 SELECT alloc.pick_location, alloc.lot_number, alloc.stored_attribute_id, SUM(alloc.quantity) AS qty
				 FROM t_allocation alloc WITH (NOLOCK)
				 WHERE alloc.wh_id = @in_vchWarehouseID
					AND alloc.item_number = @in_vchItemNumber
				 GROUP BY alloc.pick_location, alloc.lot_number, alloc.stored_attribute_id
			  ) alo
			  ON inv.location_id = alo.pick_location
			  AND ISNULL(inv.lot_number, N'-1') = ISNULL(alo.lot_number, N'-1')
			  AND ISNULL(inv.stored_attribute_id, N'-1') = ISNULL(alo.stored_attribute_id, N'-1')
			  WHERE 1=1
				AND (inv.qty - ISNULL(alo.qty,0)) > 0
				--AND (inv.qty - ISNULL(alo.qty,0)) >= @in_nQuantity	--Get location that fulfills pick first
				AND (@soonest_expiration IS NULL OR inv.expiration_date = @soonest_expiration)	--JR 20250915 If expiration set, only grab for soonest expiration
		ORDER BY SUBSTRING(location_id,LEN(location_id)-1,1) ASC,	--JR 20260316 - Prefer lower levels to pick first
			(inv.qty - ISNULL(alo.qty,0)) DESC, --Grab most quantity first
			CHARINDEX( inv.type, @c_vchLocTypes), inv.user_count, inv.expiration_date, inv.picking_flow, inv.location_id;
	END
END;
ELSE --DIA
BEGIN
    SELECT TOP 1 @out_vchLocationID = inv.location_id, @out_vchPickArea = inv.pick_area, @out_vchPickFlow = inv.picking_flow,
				@out_nQuantityAvailable = inv.qty - ISNULL(alo.qty,0), @out_vchWorkType = inv.work_type,
				@out_vchLotNumber = inv.lot_number, @out_nStoredAttributeID = inv.stored_attribute_id
	   FROM (
			 SELECT loc.location_id, loc.pick_area, RIGHT( N'000' + RTRIM(ISNULL(loc.picking_flow,N'0')), 3 ) AS picking_flow,
					   SUM(sto.actual_qty - sto.unavailable_qty) AS qty, loc.type, loc.user_count, MIN(sto.expiration_date) AS expiration_date, pka.work_type,
					   sto.lot_number, sto.stored_attribute_id
			 FROM t_stored_item sto  WITH (NOLOCK)
			 INNER JOIN t_location loc  WITH (NOLOCK)
				ON loc.wh_id = sto.wh_id
				AND loc.location_id = sto.location_id
			 INNER JOIN t_pick_area pka  WITH (NOLOCK)
				ON pka.wh_id = loc.wh_id
				AND pka.pick_area = loc.pick_area
			 INNER JOIN #tmp_item_attributes ia
				ON sto.stored_attribute_id = ia.stored_attribute_id
			 WHERE sto.wh_id = @in_vchWarehouseID
				AND sto.item_number = @in_vchItemNumber
				AND (sto.lot_number = @in_vchLotNumber OR @in_vchLotNumber IS NULL)
				AND CHARINDEX(loc.type,@c_vchLocTypes) > 0
				AND loc.status <> N'I'
				AND (sto.actual_qty - sto.unavailable_qty) > 0
				AND sto.type = @c_nStorageType
				AND sto.status = N'A'
			 GROUP BY loc.location_id, loc.pick_area, loc.picking_flow, loc.type, loc.user_count, pka.work_type, sto.lot_number, sto.stored_attribute_id
		  ) inv
		  LEFT OUTER JOIN
		  (
			 SELECT alloc.pick_location, alloc.lot_number, alloc.stored_attribute_id, SUM(alloc.quantity) AS qty
			 FROM t_allocation alloc WITH (NOLOCK)
			 WHERE alloc.wh_id = @in_vchWarehouseID
				AND alloc.item_number = @in_vchItemNumber
			 GROUP BY alloc.pick_location, alloc.lot_number, alloc.stored_attribute_id
		  ) alo
		  ON inv.location_id = alo.pick_location
		  AND ISNULL(inv.lot_number, N'-1') = ISNULL(alo.lot_number, N'-1')
		  AND ISNULL(inv.stored_attribute_id, N'-1') = ISNULL(alo.stored_attribute_id, N'-1')
		  WHERE (inv.qty - ISNULL(alo.qty,0)) >= @in_nQuantity
    ORDER BY CHARINDEX( inv.type, @c_vchLocTypes), inv.user_count, inv.expiration_date, inv.picking_flow, inv.location_id;
END;

EXIT_LABEL:

--Exit
RETURN;
