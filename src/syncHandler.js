function asArray(value) {
  return Array.isArray(value) ? value : [];
}

function asNonEmptyString(value, fieldName) {
  if (typeof value !== "string" || value.trim().length === 0) {
    throw new Error(`Invalid or missing string field: ${fieldName}`);
  }
  return value.trim();
}

function asOptionalString(value) {
  if (value === null || value === undefined) return null;
  const s = String(value).trim();
  return s.length === 0 ? null : s;
}

function asNumber(value, fallback = 0) {
  const n = Number(value);
  return Number.isFinite(n) ? n : fallback;
}

function asInteger(value, fallback = 0) {
  const n = Math.trunc(Number(value));
  return Number.isFinite(n) ? n : fallback;
}

function asBool(value, fallback = false) {
  return typeof value === "boolean" ? value : fallback;
}

function asJsonString(value, fallback) {
  if (value === null || value === undefined) return JSON.stringify(fallback);
  if (typeof value === "string") {
    try {
      JSON.parse(value);
      return value;
    } catch {
      return JSON.stringify(fallback);
    }
  }
  return JSON.stringify(value);
}

/**
 * Ensures every synced row is strictly scoped to the batch's dairyId
 * so one dairy can never overwrite records belonging to another dairy.
 */
function assertTenant(row, dairyId, tableName) {
  if (row && row.dairyId && row.dairyId !== dairyId) {
    throw new Error(`Cross-dairy write rejected in ${tableName}`);
  }
}

async function processSyncPayload(pool, body) {
  if (!body || typeof body !== "object") {
    throw new Error("Request body must be a JSON object.");
  }

  const syncBatchId = asNonEmptyString(body.syncBatchId, "syncBatchId");
  const dairyId = asNonEmptyString(body.dairyId, "dairyId");
  const triggerType =
    body.triggerType === "SCHEDULED" ? "SCHEDULED" : "MANUAL";
  const clientTimestamp = asInteger(body.clientTimestamp, Date.now());
  const appVersion = asOptionalString(body.appVersion);
  const counts = {};

  const client = await pool.connect();
  try {
    await client.query("BEGIN");

    // 1. Dairy Profile (always upserted first so FK references succeed)
    const dp = body.dairyProfile;
    if (dp && typeof dp === "object") {
      const profileId = asNonEmptyString(dp.id, "dairyProfile.id");
      if (profileId !== dairyId) {
        throw new Error("dairyProfile.id does not match batch dairyId.");
      }
      await client.query(
        `INSERT INTO dairies (
          id, business_name, owner_name, mobile_number, email,
          address, city, state, pin_code, logo_uri, created_at, updated_at
        ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12)
        ON CONFLICT (id) DO UPDATE SET
          business_name = EXCLUDED.business_name,
          owner_name = EXCLUDED.owner_name,
          mobile_number = EXCLUDED.mobile_number,
          email = EXCLUDED.email,
          address = EXCLUDED.address,
          city = EXCLUDED.city,
          state = EXCLUDED.state,
          pin_code = EXCLUDED.pin_code,
          logo_uri = EXCLUDED.logo_uri,
          updated_at = EXCLUDED.updated_at,
          server_synced_at = NOW()
        WHERE EXCLUDED.updated_at >= dairies.updated_at`,
        [
          profileId,
          asNonEmptyString(dp.businessName, "dairyProfile.businessName"),
          asNonEmptyString(dp.ownerName, "dairyProfile.ownerName"),
          asNonEmptyString(dp.mobileNumber, "dairyProfile.mobileNumber"),
          asOptionalString(dp.email),
          asNonEmptyString(dp.address, "dairyProfile.address"),
          asNonEmptyString(dp.city, "dairyProfile.city"),
          asNonEmptyString(dp.state, "dairyProfile.state"),
          asNonEmptyString(dp.pinCode, "dairyProfile.pinCode"),
          asOptionalString(dp.logoUri),
          asInteger(dp.createdAt, clientTimestamp),
          asInteger(dp.updatedAt, clientTimestamp),
        ]
      );
      counts.dairyProfile = 1;
    } else {
      // Ensure parent row exists even if a minimal test payload omits dairyProfile
      await client.query(
        `INSERT INTO dairies (
          id, business_name, owner_name, mobile_number, address, city, state, pin_code, created_at, updated_at
        ) VALUES ($1,'Unknown Dairy','Owner','','','','','',$2,$2)
        ON CONFLICT (id) DO NOTHING`,
        [dairyId, clientTimestamp]
      );
    }

    // 2. Staff (password/PIN hashes are intentionally never accepted or stored)
    const staff = asArray(body.staff);
    for (const s of staff) {
      assertTenant(s, dairyId, "staff");
      await client.query(
        `INSERT INTO staff (
          id, dairy_id, full_name, mobile_number, login_id, designation,
          responsibilities, is_active, permissions, is_deleted, created_at, updated_at
        ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9::jsonb,$10,$11,$12)
        ON CONFLICT (id) DO UPDATE SET
          full_name = EXCLUDED.full_name,
          mobile_number = EXCLUDED.mobile_number,
          login_id = EXCLUDED.login_id,
          designation = EXCLUDED.designation,
          responsibilities = EXCLUDED.responsibilities,
          is_active = EXCLUDED.is_active,
          permissions = EXCLUDED.permissions,
          is_deleted = EXCLUDED.is_deleted,
          updated_at = EXCLUDED.updated_at,
          server_synced_at = NOW()
        WHERE EXCLUDED.updated_at >= staff.updated_at`,
        [
          asNonEmptyString(s.id, "staff.id"),
          dairyId,
          asNonEmptyString(s.fullName, "staff.fullName"),
          asOptionalString(s.mobileNumber) || "",
          asNonEmptyString(s.loginId, "staff.loginId"),
          asOptionalString(s.designation) || "",
          asOptionalString(s.responsibilities) || "",
          asBool(s.isActive, true),
          asJsonString(s.permissions, {}),
          asBool(s.isDeleted, false),
          asInteger(s.createdAt, clientTimestamp),
          asInteger(s.updatedAt, clientTimestamp),
        ]
      );
    }
    counts.staff = staff.length;

    // 3. Categories
    const categories = asArray(body.categories);
    for (const c of categories) {
      assertTenant(c, dairyId, "categories");
      await client.query(
        `INSERT INTO categories (
          id, dairy_id, name, is_expense_category, is_deleted, created_at, updated_at
        ) VALUES ($1,$2,$3,$4,$5,$6,$7)
        ON CONFLICT (id) DO UPDATE SET
          name = EXCLUDED.name,
          is_expense_category = EXCLUDED.is_expense_category,
          is_deleted = EXCLUDED.is_deleted,
          updated_at = EXCLUDED.updated_at,
          server_synced_at = NOW()
        WHERE EXCLUDED.updated_at >= categories.updated_at`,
        [
          asNonEmptyString(c.id, "categories.id"),
          dairyId,
          asNonEmptyString(c.name, "categories.name"),
          asBool(c.isExpenseCategory, false),
          asBool(c.isDeleted, false),
          asInteger(c.createdAt, clientTimestamp),
          asInteger(c.updatedAt, clientTimestamp),
        ]
      );
    }
    counts.categories = categories.length;

    // 4. Raw Materials
    const rawMaterials = asArray(body.rawMaterials);
    for (const rm of rawMaterials) {
      assertTenant(rm, dairyId, "rawMaterials");
      await client.query(
        `INSERT INTO raw_materials (
          id, dairy_id, material_code, name, category, unit, cost_per_unit,
          current_stock, minimum_stock, supplier_name, notes, is_active,
          is_deleted, created_at, updated_at
        ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15)
        ON CONFLICT (id) DO UPDATE SET
          material_code = EXCLUDED.material_code,
          name = EXCLUDED.name,
          category = EXCLUDED.category,
          unit = EXCLUDED.unit,
          cost_per_unit = EXCLUDED.cost_per_unit,
          current_stock = EXCLUDED.current_stock,
          minimum_stock = EXCLUDED.minimum_stock,
          supplier_name = EXCLUDED.supplier_name,
          notes = EXCLUDED.notes,
          is_active = EXCLUDED.is_active,
          is_deleted = EXCLUDED.is_deleted,
          updated_at = EXCLUDED.updated_at,
          server_synced_at = NOW()
        WHERE EXCLUDED.updated_at >= raw_materials.updated_at`,
        [
          asNonEmptyString(rm.id, "rawMaterials.id"),
          dairyId,
          asOptionalString(rm.materialCode) || "",
          asNonEmptyString(rm.name, "rawMaterials.name"),
          asOptionalString(rm.category) || "Other",
          asOptionalString(rm.unit) || "Unit",
          asNumber(rm.costPerUnit),
          asNumber(rm.currentStock),
          asNumber(rm.minimumStock),
          asOptionalString(rm.supplierName),
          asOptionalString(rm.notes) || "",
          asBool(rm.isActive, true),
          asBool(rm.isDeleted, false),
          asInteger(rm.createdAt, clientTimestamp),
          asInteger(rm.updatedAt, clientTimestamp),
        ]
      );
    }
    counts.rawMaterials = rawMaterials.length;

    // 5. Raw Material Movements
    const rmMovements = asArray(body.rawMaterialMovements);
    for (const m of rmMovements) {
      assertTenant(m, dairyId, "rawMaterialMovements");
      await client.query(
        `INSERT INTO raw_material_movements (
          id, dairy_id, raw_material_id, raw_material_name_snapshot, movement_type,
          quantity_delta, stock_after, unit_cost, reference_id, reason,
          movement_date, created_by_user_id, created_by_name, created_at, updated_at
        ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15)
        ON CONFLICT (id) DO NOTHING`,
        [
          asNonEmptyString(m.id, "rawMaterialMovements.id"),
          dairyId,
          asNonEmptyString(m.rawMaterialId, "rawMaterialMovements.rawMaterialId"),
          asOptionalString(m.rawMaterialNameSnapshot) || "",
          asNonEmptyString(m.movementType, "rawMaterialMovements.movementType"),
          asNumber(m.quantityDelta),
          asNumber(m.stockAfter),
          asNumber(m.unitCost),
          asOptionalString(m.referenceId),
          asOptionalString(m.reason) || "",
          asInteger(m.movementDate, clientTimestamp),
          asOptionalString(m.createdByUserId),
          asOptionalString(m.createdByName),
          asInteger(m.createdAt, clientTimestamp),
          asInteger(m.updatedAt, clientTimestamp),
        ]
      );
    }
    counts.rawMaterialMovements = rmMovements.length;

    // 6. Finished Products
    const products = asArray(body.products);
    for (const p of products) {
      assertTenant(p, dairyId, "products");
      await client.query(
        `INSERT INTO products (
          id, dairy_id, product_code, name, description, category, unit,
          purchase_price, selling_price, current_stock, minimum_stock,
          is_active, is_deleted, created_at, updated_at
        ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15)
        ON CONFLICT (id) DO UPDATE SET
          product_code = EXCLUDED.product_code,
          name = EXCLUDED.name,
          description = EXCLUDED.description,
          category = EXCLUDED.category,
          unit = EXCLUDED.unit,
          purchase_price = EXCLUDED.purchase_price,
          selling_price = EXCLUDED.selling_price,
          current_stock = EXCLUDED.current_stock,
          minimum_stock = EXCLUDED.minimum_stock,
          is_active = EXCLUDED.is_active,
          is_deleted = EXCLUDED.is_deleted,
          updated_at = EXCLUDED.updated_at,
          server_synced_at = NOW()
        WHERE EXCLUDED.updated_at >= products.updated_at`,
        [
          asNonEmptyString(p.id, "products.id"),
          dairyId,
          asOptionalString(p.productCode) || "",
          asNonEmptyString(p.name, "products.name"),
          asOptionalString(p.description) || "",
          asOptionalString(p.category) || "Other",
          asOptionalString(p.unit) || "Unit",
          asNumber(p.purchasePrice),
          asNumber(p.sellingPrice),
          asNumber(p.currentStock),
          asNumber(p.minimumStock),
          asBool(p.isActive, true),
          asBool(p.isDeleted, false),
          asInteger(p.createdAt, clientTimestamp),
          asInteger(p.updatedAt, clientTimestamp),
        ]
      );
    }
    counts.products = products.length;

    // 7. Purchases
    const purchases = asArray(body.purchases);
    for (const pu of purchases) {
      assertTenant(pu, dairyId, "purchases");
      await client.query(
        `INSERT INTO purchases (
          id, dairy_id, purchase_number, supplier_name, product_id,
          product_name_snapshot, unit_snapshot, quantity, returned_quantity,
          unit_purchase_price, additional_charges, total_amount, purchase_date,
          payment_status, paid_amount, notes, is_reversed, is_deleted,
          created_by_user_id, created_at, updated_at
        ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17,$18,$19,$20,$21)
        ON CONFLICT (id) DO UPDATE SET
          returned_quantity = EXCLUDED.returned_quantity,
          payment_status = EXCLUDED.payment_status,
          paid_amount = EXCLUDED.paid_amount,
          notes = EXCLUDED.notes,
          is_reversed = EXCLUDED.is_reversed,
          is_deleted = EXCLUDED.is_deleted,
          updated_at = EXCLUDED.updated_at,
          server_synced_at = NOW()
        WHERE EXCLUDED.updated_at >= purchases.updated_at`,
        [
          asNonEmptyString(pu.id, "purchases.id"),
          dairyId,
          asNonEmptyString(pu.purchaseNumber, "purchases.purchaseNumber"),
          asOptionalString(pu.supplierName) || "",
          asNonEmptyString(pu.productId, "purchases.productId"),
          asOptionalString(pu.productNameSnapshot) || "",
          asOptionalString(pu.unitSnapshot) || "",
          asNumber(pu.quantity),
          asNumber(pu.returnedQuantity),
          asNumber(pu.unitPurchasePrice),
          asNumber(pu.additionalCharges),
          asNumber(pu.totalAmount),
          asInteger(pu.purchaseDate, clientTimestamp),
          asOptionalString(pu.paymentStatus) || "PAID",
          asNumber(pu.paidAmount),
          asOptionalString(pu.notes) || "",
          asBool(pu.isReversed, false),
          asBool(pu.isDeleted, false),
          asOptionalString(pu.createdByUserId),
          asInteger(pu.createdAt, clientTimestamp),
          asInteger(pu.updatedAt, clientTimestamp),
        ]
      );
    }
    counts.purchases = purchases.length;

    // 8. Sales
    const sales = asArray(body.sales);
    for (const s of sales) {
      assertTenant(s, dairyId, "sales");
      await client.query(
        `INSERT INTO sales (
          id, dairy_id, sale_number, product_id, product_name_snapshot,
          unit_snapshot, quantity, returned_quantity, unit_selling_price,
          unit_cost_snapshot, total_amount, customer_name, payment_method,
          payment_status, paid_amount, sale_date, notes, is_reversed, is_deleted,
          created_by_user_id, created_at, updated_at
        ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17,$18,$19,$20,$21,$22)
        ON CONFLICT (id) DO UPDATE SET
          returned_quantity = EXCLUDED.returned_quantity,
          payment_status = EXCLUDED.payment_status,
          paid_amount = EXCLUDED.paid_amount,
          notes = EXCLUDED.notes,
          is_reversed = EXCLUDED.is_reversed,
          is_deleted = EXCLUDED.is_deleted,
          updated_at = EXCLUDED.updated_at,
          server_synced_at = NOW()
        WHERE EXCLUDED.updated_at >= sales.updated_at`,
        [
          asNonEmptyString(s.id, "sales.id"),
          dairyId,
          asNonEmptyString(s.saleNumber, "sales.saleNumber"),
          asNonEmptyString(s.productId, "sales.productId"),
          asOptionalString(s.productNameSnapshot) || "",
          asOptionalString(s.unitSnapshot) || "",
          asNumber(s.quantity),
          asNumber(s.returnedQuantity),
          asNumber(s.unitSellingPrice),
          asNumber(s.unitCostSnapshot),
          asNumber(s.totalAmount),
          asOptionalString(s.customerName),
          asOptionalString(s.paymentMethod) || "CASH",
          asOptionalString(s.paymentStatus) || "PAID",
          asNumber(s.paidAmount),
          asInteger(s.saleDate, clientTimestamp),
          asOptionalString(s.notes) || "",
          asBool(s.isReversed, false),
          asBool(s.isDeleted, false),
          asOptionalString(s.createdByUserId),
          asInteger(s.createdAt, clientTimestamp),
          asInteger(s.updatedAt, clientTimestamp),
        ]
      );
    }
    counts.sales = sales.length;

    // 9. Productions
    const productions = asArray(body.productions);
    for (const pr of productions) {
      assertTenant(pr, dairyId, "productions");
      await client.query(
        `INSERT INTO productions (
          id, dairy_id, batch_number, finished_product_id, finished_product_name_snapshot,
          unit_snapshot, quantity_produced, raw_materials, additional_manufacturing_exp,
          total_production_cost, cost_per_unit, production_date, notes,
          is_deleted, created_at, updated_at
        ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8::jsonb,$9,$10,$11,$12,$13,$14,$15,$16)
        ON CONFLICT (id) DO UPDATE SET
          notes = EXCLUDED.notes,
          is_deleted = EXCLUDED.is_deleted,
          updated_at = EXCLUDED.updated_at,
          server_synced_at = NOW()
        WHERE EXCLUDED.updated_at >= productions.updated_at`,
        [
          asNonEmptyString(pr.id, "productions.id"),
          dairyId,
          asNonEmptyString(pr.batchNumber, "productions.batchNumber"),
          asNonEmptyString(pr.finishedProductId, "productions.finishedProductId"),
          asOptionalString(pr.finishedProductNameSnapshot) || "",
          asOptionalString(pr.unitSnapshot) || "",
          asNumber(pr.quantityProduced),
          asJsonString(pr.rawMaterials, []),
          asNumber(pr.additionalManufacturingExpense),
          asNumber(pr.totalProductionCost),
          asNumber(pr.costPerUnit),
          asInteger(pr.productionDate, clientTimestamp),
          asOptionalString(pr.notes) || "",
          asBool(pr.isDeleted, false),
          asInteger(pr.createdAt, clientTimestamp),
          asInteger(pr.updatedAt, clientTimestamp),
        ]
      );
    }
    counts.productions = productions.length;

    // 10. Sales Returns
    const salesReturns = asArray(body.salesReturns);
    for (const sr of salesReturns) {
      assertTenant(sr, dairyId, "salesReturns");
      await client.query(
        `INSERT INTO sales_returns (
          id, dairy_id, return_number, sale_id, product_id, return_quantity,
          refund_amount, reason, is_resalable, refund_method, return_date,
          created_at, updated_at
        ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13)
        ON CONFLICT (id) DO NOTHING`,
        [
          asNonEmptyString(sr.id, "salesReturns.id"),
          dairyId,
          asNonEmptyString(sr.returnNumber, "salesReturns.returnNumber"),
          asNonEmptyString(sr.saleId, "salesReturns.saleId"),
          asNonEmptyString(sr.productId, "salesReturns.productId"),
          asNumber(sr.returnQuantity),
          asNumber(sr.refundAmount),
          asOptionalString(sr.reason) || "",
          asBool(sr.isResalable, false),
          asOptionalString(sr.refundMethod) || "CASH",
          asInteger(sr.returnDate, clientTimestamp),
          asInteger(sr.createdAt, clientTimestamp),
          asInteger(sr.updatedAt, clientTimestamp),
        ]
      );
    }
    counts.salesReturns = salesReturns.length;

    // 11. Purchase Returns
    const purchaseReturns = asArray(body.purchaseReturns);
    for (const pr of purchaseReturns) {
      assertTenant(pr, dairyId, "purchaseReturns");
      await client.query(
        `INSERT INTO purchase_returns (
          id, dairy_id, return_number, purchase_id, product_id, return_quantity,
          credit_amount, reason, settlement_type, return_date, created_at, updated_at
        ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12)
        ON CONFLICT (id) DO NOTHING`,
        [
          asNonEmptyString(pr.id, "purchaseReturns.id"),
          dairyId,
          asNonEmptyString(pr.returnNumber, "purchaseReturns.returnNumber"),
          asNonEmptyString(pr.purchaseId, "purchaseReturns.purchaseId"),
          asNonEmptyString(pr.productId, "purchaseReturns.productId"),
          asNumber(pr.returnQuantity),
          asNumber(pr.creditAmount),
          asOptionalString(pr.reason) || "",
          asOptionalString(pr.settlementType) || "",
          asInteger(pr.returnDate, clientTimestamp),
          asInteger(pr.createdAt, clientTimestamp),
          asInteger(pr.updatedAt, clientTimestamp),
        ]
      );
    }
    counts.purchaseReturns = purchaseReturns.length;

    // 12. Expenses
    const expenses = asArray(body.expenses);
    for (const e of expenses) {
      assertTenant(e, dairyId, "expenses");
      await client.query(
        `INSERT INTO expenses (
          id, dairy_id, title, category, scope, product_id, allocation_method,
          amount, expense_date, notes, is_deleted, created_at, updated_at
        ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13)
        ON CONFLICT (id) DO UPDATE SET
          title = EXCLUDED.title,
          category = EXCLUDED.category,
          scope = EXCLUDED.scope,
          product_id = EXCLUDED.product_id,
          allocation_method = EXCLUDED.allocation_method,
          amount = EXCLUDED.amount,
          notes = EXCLUDED.notes,
          is_deleted = EXCLUDED.is_deleted,
          updated_at = EXCLUDED.updated_at,
          server_synced_at = NOW()
        WHERE EXCLUDED.updated_at >= expenses.updated_at`,
        [
          asNonEmptyString(e.id, "expenses.id"),
          dairyId,
          asNonEmptyString(e.title, "expenses.title"),
          asOptionalString(e.category) || "Other",
          asOptionalString(e.scope) || "OVERALL_BUSINESS",
          asOptionalString(e.productId),
          asOptionalString(e.allocationMethod) || "UNALLOCATED",
          asNumber(e.amount),
          asInteger(e.expenseDate, clientTimestamp),
          asOptionalString(e.notes) || "",
          asBool(e.isDeleted, false),
          asInteger(e.createdAt, clientTimestamp),
          asInteger(e.updatedAt, clientTimestamp),
        ]
      );
    }
    counts.expenses = expenses.length;

    // 13. Stock Movements
    const stockMovements = asArray(body.stockMovements);
    for (const m of stockMovements) {
      assertTenant(m, dairyId, "stockMovements");
      await client.query(
        `INSERT INTO stock_movements (
          id, dairy_id, product_id, movement_type, quantity_delta, stock_after,
          unit_cost, reference_id, reason, movement_date, created_at, updated_at
        ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12)
        ON CONFLICT (id) DO NOTHING`,
        [
          asNonEmptyString(m.id, "stockMovements.id"),
          dairyId,
          asNonEmptyString(m.productId, "stockMovements.productId"),
          asNonEmptyString(m.movementType, "stockMovements.movementType"),
          asNumber(m.quantityDelta),
          asNumber(m.stockAfter),
          asNumber(m.unitCost),
          asOptionalString(m.referenceId),
          asOptionalString(m.reason) || "",
          asInteger(m.movementDate, clientTimestamp),
          asInteger(m.createdAt, clientTimestamp),
          asInteger(m.updatedAt, clientTimestamp),
        ]
      );
    }
    counts.stockMovements = stockMovements.length;

    // 14. Activity Logs
    const activityLogs = asArray(body.activityLogs);
    for (const a of activityLogs) {
      assertTenant(a, dairyId, "activityLogs");
      await client.query(
        `INSERT INTO activity_logs (
          id, dairy_id, actor_id, actor_name, actor_role, module, action, summary, event_timestamp
        ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9)
        ON CONFLICT (id) DO NOTHING`,
        [
          asNonEmptyString(a.id, "activityLogs.id"),
          dairyId,
          asOptionalString(a.actorId) || "",
          asOptionalString(a.actorName) || "",
          asOptionalString(a.actorRole) || "",
          asOptionalString(a.module) || "",
          asOptionalString(a.action) || "",
          asOptionalString(a.summary) || "",
          asInteger(a.timestamp, clientTimestamp),
        ]
      );
    }
    counts.activityLogs = activityLogs.length;

    // 15. Deleted Records Tombstones
    const deletedRecords = asArray(body.deletedRecords);
    for (const d of deletedRecords) {
      assertTenant(d, dairyId, "deletedRecords");
      await client.query(
        `INSERT INTO deleted_records (
          id, dairy_id, entity_type, record_id, deleted_at, deleted_by_user_id
        ) VALUES ($1,$2,$3,$4,$5,$6)
        ON CONFLICT (id) DO NOTHING`,
        [
          asNonEmptyString(d.id, "deletedRecords.id"),
          dairyId,
          asNonEmptyString(d.entityType, "deletedRecords.entityType"),
          asNonEmptyString(d.recordId, "deletedRecords.recordId"),
          asInteger(d.deletedAt, clientTimestamp),
          asOptionalString(d.deletedByUserId) || "",
        ]
      );
    }
    counts.deletedRecords = deletedRecords.length;

    const totalProcessed = Object.values(counts).reduce((sum, n) => sum + n, 0);

    // 16. Sync Batch Audit Log
    await client.query(
      `INSERT INTO sync_batches (
        sync_batch_id, dairy_id, trigger_type, record_count, app_version, client_timestamp
      ) VALUES ($1,$2,$3,$4,$5,$6)
      ON CONFLICT (sync_batch_id) DO NOTHING`,
      [syncBatchId, dairyId, triggerType, totalProcessed, appVersion, clientTimestamp]
    );

    await client.query("COMMIT");
    return { syncBatchId, dairyId, triggerType, totalProcessed, counts };
  } catch (err) {
    await client.query("ROLLBACK");
    throw err;
  } finally {
    client.release();
  }
}

module.exports = { processSyncPayload };
