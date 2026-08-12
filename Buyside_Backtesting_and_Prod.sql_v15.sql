

/* =====================================================================================
   BUYSIDE RATE-BASED BASELINE BACKTEST PIPELINE  —  v15
   =====================================================================================

   OVERVIEW
   --------
   This file implements the full end-to-end buyside buy-profit forecast backtest pipeline.
   It covers data prep, rate estimation, forecast generation, UAT evaluation, forward
   scoring, and diagnostic QC queries.

   The pipeline executes in the following major phases:

     PRE-PROCESSING
       WITH_DECREASE_FLAG      — Tags materials that have experienced historical WAC price
                                 decreases, used downstream to control the EXCL_WAC_DECREASE
                                 evaluation scope.

     DATA FOUNDATION (Steps 0–3)
       BUYSIDE_BT_RUNS         — Defines three backtest windows (BT_2024_01, BT_2024_06,
                                 BT_2025_01), each with a jump-off month, lookback period,
                                 and forecast horizon through June 2026.
       BUYSIDE_BT_TXN_BASE     — Pulls clean pharma transaction data from COPA, joins product
                                 attributes (manufacturer, AHFS class, product family, NDC),
                                 and applies row-level exclusions (returns, negative WAC,
                                 OTC/Gx OTHER categories).
       BUYSIDE_BT_MONTHLY_ACTUALS — Aggregates transactions to monthly material/NDC level
                                 and computes rate fields (BUY_PROFIT_RATE, FFS_RATE, etc.).
       BUYSIDE_BT_MONTHLY_PANEL   — Scaffolds a complete calendar grid (Jan 2022–Jun 2026)
                                 for all materials, so every material has one row per month
                                 regardless of whether it was observed.

     RATE ESTIMATION (Steps 4–6)
       BUYSIDE_BT_ROLLING12_ACTUALS  — Computes rolling 12-month actuals and rate signals at
                                 the material/NDC level. Flags materials with insufficient or
                                 invalid rate history.
       BUYSIDE_NEGATIVE_BUYPROFIT_HISTORY  — Flags materials that have ever had negative buy
                                 profit, excluding them from fallback rate pools.
       BUYSIDE_BT_EVAL_SCOPES  — Defines three evaluation views: ALL_ROWS (FULL PORTFOLIO except Returns), ALL_VALID_ROWS (Includes negative buy profit),  and EXCL_WAC_DECREASE (UAT -> Excludes products with negative BP and WAC Decreases).
       BUYSIDE_BT_FALLBACK_GROUP_PARAMS  — Builds WAC-weighted fallback rates at the product
                                 family and manufacturer level, using only pre-anchor history.
       BUYSIDE_BT_LAST_VALID_MATERIAL  — Identifies the most recent valid material-level rate
                                 signal prior to the anchor month (for carry-forward use).
       BUYSIDE_BT_FORECAST_UNIVERSE   — Freezes the set of materials to be forecast as of each
                                 backtest run's anchor month, with UAT eligibility flags.
       BUYSIDE_BT_PARAMS       — Assigns one forecast parameter source per material using a
                                 five-level hierarchy: MATERIAL → MATERIAL_CARRY_FORWARD →
                                 PRODUCT_FAMILY → MANUFACTURER → ZERO_DEFAULT.
       BUYSIDE_BT_MATERIAL_SEASONALITY    — Computes material-level Jan/Feb seasonal factors.
       BUYSIDE_BT_PRODUCT_FAMILY_SEASONALITY — Computes product-family + manufacturer Jan/Feb
                                 seasonal factors.

     FORECAST GENERATION (Steps 7–9)
       BUYSIDE_BT_MONTHLY_FORECAST  — Applies forecast rates (with Jan/Feb seasonality) to
                                 actual future-month WAC to produce dollarized forecasts.
       BUYSIDE_BT_COMBINED_MONTHLY  — Unions pre-jump-off actuals with post-jump-off forecasts
                                 into a single chronological series per material.
       BUYSIDE_BT_ROLLING12_FORECAST — Computes rolling 12M forecast window metrics.

     EVALUATION (Steps 10–10C)
       BUYSIDE_BT_EVAL_DETAIL         — Raw monthly forecast vs. actual comparison rows.
       BUYSIDE_BT_EVAL_DETAIL_CLEAN   — Clean evaluation table with COALESCE defaults, error
                                 metrics (rate point diff, dollar diff, WAPE numerators),
                                 WAC-rank-based product segmentation (Top100 vs REST), and
                                 the include_in_final_uat_flag.
       BUYSIDE_BT_POST_ANCHOR_SHIFT_FLAGS — Identifies materials where the buy-profit rate
                                 shifted materially after the anchor month, distinguishing
                                 post-anchor business change from model error.
       BUYSIDE_BT_EVAL_DETAIL_CLEAN_SHIFT — Joins shift flags onto every monthly eval row.

     FORWARD SCORING (Steps 11A–11G)
       BUYSIDE_FORWARD_SCORE_CONFIG   — Defines the production scoring run configuration
                                 (anchor month, rate window, forecast horizon).
       BUYSIDE_FORWARD_SCORE_UNIVERSE — Pulls the anchor-month material universe for live scoring.
       BUYSIDE_FORWARD_SCORE_PARAMS   — Assigns forecast rates using the same hierarchy as the
                                 backtest (MATERIAL → PRODUCT_FAMILY → MANUFACTURER → ZERO_DEFAULT).
       BUYSIDE_FORWARD_MATERIAL_SEASONALITY / PRODUCT_FAMILY_SEASONALITY — Forward versions
                                 of the Jan/Feb seasonal adjustments.
       BUYSIDE_FORWARD_MONTH_TEMPLATE — 60-month forward calendar scaffold.
       BUYSIDE_FORWARD_BUYSIDE_SCORE  — Final production score table: one row per
                                 material/NDC/forecast month for the next 60 months.

     DIAGNOSTIC QC (trailing SELECTs)
       A series of SELECT-only queries (not persisted) that QC row counts, flag distributions,
       seasonality impact, post-anchor shift analysis, UAT population exclusions, failure
       explanation buckets, and negotiation candidate identification.

   FORECAST METHODOLOGY SUMMARY
   -----------------------------
   - The model forecasts rates, not dollars. Dollar outputs are derived by applying rates to WAC.
   - Primary forecast target: BUY_PROFIT_RATE = BUY_PROFIT / WAC
   - Secondary targets: FFS_RATE, VCD_RATE, RDC_RATE, OTHER_BUYSIDE_RATE
   - A valid material signal requires >= 6 observed months in the rolling 12M window
     with rolling_12m_wac >= 100 and buy_profit_rate between 0 and 1.
   - If no valid material signal exists, the model falls back to carry-forward → product
     family → manufacturer → zero default (in that priority order).
   - Jan and Feb receive a seasonality adjustment (downward only in the current design)
     based on the historical ratio of that month's rate to the overall rate.
   - WAC decrease materials are flagged but not excluded from forecast generation.
     They are excluded from the EXCL_WAC_DECREASE evaluation scope.

   ROW-LEVEL EXCLUSIONS (applied in Step 1 transaction base)
   ----------------------------------------------------------
   - Returns: BILL_TYPE_CD = 'ZPCR' excluded
   - Negative WAC rows: excluded
   - OTC and Gx OTHER categories: excluded
   - BUS_TYPE_CD IN ('18','19','20'): excluded (non-pharma business types)
   - Only active items (ITM_CTVTY_CDE = 'A') retained

   BACKTEST RUNS
   -------------
   - BT_2024_01: Jump-off Jan 2024, 2-year lookback, evaluates through Jun 2026
   - BT_2024_06: Jump-off Jun 2024, 2-year lookback, evaluates through Jun 2026
   - BT_2025_01: Jump-off Jan 2025, 1-year lookback, evaluates through Jun 2026
                 (Primary run used for UAT and dashboard reporting)

   ===================================================================================== */




/* =====================================================================================
   PRE-PROCESSING: WAC DECREASE FLAG TABLE
   =====================================================================================
   Purpose:
     Build a material-level flag table identifying products that have experienced any
     historical WAC price decrease. This is used downstream to support the
     EXCL_WAC_DECREASE evaluation scope, which removes these materials from accuracy
     measurement to avoid penalizing the model for pricing volatility that can't be
     forecast from rate history alone.

   Output columns:
     has_decrease_flag             — 1 if any month-over-month WAC decrease was observed
     has_significant_decrease_flag — 1 if any decrease was >= 5%
     decrease_event_count          — Number of months with a decrease
     significant_decrease_event_count — Number of months with a >= 5% decrease
     first_decrease_dt / last_decrease_dt — Date range of decrease events
     min_decrease_pct              — Largest (most negative) single-month pct change

   Note: This table is joined into Step 1 (TXN_BASE) and propagated through the
   pipeline. The primary flag used by eval scopes is has_decrease_flag.
   ===================================================================================== */

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.WITH_DECREASE_FLAG AS

/* =========================================================
   CTE 1: BASE ACTUALS
   Pull clean monthly WAC price history per material/NDC from
   the WAC price index backtest table (WAC_PI_BT_ACTUAL_WAC_MONTHLY_v9).
   One row per material / calendar month.
========================================================= */
WITH base_actuals AS (
    SELECT
        ndc_nmbr,
        mtrl_num,
        cal_month_start_dt,
        actual_wac
    FROM uspd_analytics_den.analytics_gold.WAC_PI_BT_ACTUAL_WAC_MONTHLY_v9
),

/* =========================================================
   CTE 2: PRICE CHANGE CALCULATION
   Use LAG() to compare each month's WAC to the prior month's
   WAC within the same material, enabling month-over-month
   price change detection.
========================================================= */

price_changes AS (
    SELECT
        b.*,

        LAG(actual_wac) OVER (
            PARTITION BY mtrl_num
            ORDER BY cal_month_start_dt
        ) AS prev_wac_price

    FROM base_actuals b
),

/* Classify each month as a decrease event or significant (>= 5%) decrease event. */
classified_changes AS (
    SELECT
        mtrl_num,
        ndc_nmbr,
        cal_month_start_dt,
        actual_wac,
        prev_wac_price,

        /* Percent change from prior month WAC; NULL if no prior period exists */
        CASE
            WHEN prev_wac_price IS NOT NULL AND prev_wac_price <> 0
            THEN (actual_wac - prev_wac_price) / prev_wac_price
        END AS price_change_pct,

        /* Flag any month where WAC dropped compared to prior month */
        CASE
            WHEN prev_wac_price IS NOT NULL
             AND actual_wac < prev_wac_price
            THEN 1 ELSE 0
        END AS decrease_event_flag,

        /* Flag months where WAC dropped by 5% or more (significant decrease threshold) */
        CASE
            WHEN prev_wac_price IS NOT NULL
             AND prev_wac_price <> 0
             AND (actual_wac - prev_wac_price) / prev_wac_price <= -0.05
            THEN 1 ELSE 0
        END AS significant_decrease_event_flag

    FROM price_changes
),

/* =========================================================
   CTE 3: MATERIAL-LEVEL DECREASE FLAGS
   Roll up row-level decrease events to a single summary row
   per material. This produces the flags that are joined into
   the transaction base and propagated throughout the pipeline.
   The key output is has_decrease_flag (used by EXCL_WAC_DECREASE scope).
========================================================= */

decrease_flags AS (
    SELECT
        mtrl_num,

        MAX(decrease_event_flag) AS has_decrease_flag,

        MAX(significant_decrease_event_flag) AS has_significant_decrease_flag,

        COUNT(CASE WHEN decrease_event_flag = 1 THEN 1 END) AS decrease_event_count,

        COUNT(CASE WHEN significant_decrease_event_flag = 1 THEN 1 END) 
            AS significant_decrease_event_count,

        MIN(CASE WHEN decrease_event_flag = 1 THEN cal_month_start_dt END) 
            AS first_decrease_dt,

        MAX(CASE WHEN decrease_event_flag = 1 THEN cal_month_start_dt END) 
            AS last_decrease_dt,

        MIN(price_change_pct) AS min_decrease_pct

    FROM classified_changes
    GROUP BY mtrl_num
),

/* =========================================================
   CTE 4: BASE EVALUATION TABLE
   Pull the pre-built evaluation detail table (WAC_PI_BT_EVAL_DETAIL_v9),
   which contains the forecast vs. actual comparison rows for the
   WAC price index backtest. This is the base to which decrease flags
   are joined in the final output.
========================================================= */

eval_base AS (
    SELECT *
    FROM uspd_analytics_den.analytics_gold.WAC_PI_BT_EVAL_DETAIL_v9
),

/* =========================================================
   CTE 5: FINAL JOIN — ATTACH DECREASE FLAGS TO EVAL ROWS
   Left-join the material-level decrease summary onto every
   evaluation row. COALESCE ensures materials with no decrease
   history receive a 0 flag rather than NULL.
========================================================= */

final AS (
    SELECT
        e.*,
        COALESCE(d.has_decrease_flag, 0) AS has_decrease_flag,
        COALESCE(d.has_significant_decrease_flag, 0) AS has_significant_decrease_flag,
        d.decrease_event_count,
        d.significant_decrease_event_count,
        d.first_decrease_dt,
        d.last_decrease_dt,
        d.min_decrease_pct

    FROM eval_base e
    LEFT JOIN decrease_flags d
      ON e.mtrl_num = d.mtrl_num
)

SELECT *
FROM final;



-- SELECT * FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_RUNS_v7;

/* ---------------------------------------------------------------------
   STEP 0: BACKTEST RUN DEFINITIONS
   ---------------------------------------------------------------------

   Purpose:
     Define the three backtest windows used to evaluate the rate-based
     buyside forecast model. Each run represents a different hypothetical
     "as of" date from which we simulate a forward-looking forecast and
     compare it to what actually happened.

   Key fields per run:
     run_id             — Unique label for the backtest scenario
     jump_off_month     — First forecast month (first month with no actuals at model time)
     lookback_years     — How many prior years of history were available at jump-off
     history_start_dt   — Start of the historical training window
     history_end_dt     — End of the historical training window (day before jump-off)
     anchor_month       — Last month of available history (= jump_off_month minus 1 month)
     forecast_start_month / forecast_end_month — The full forecast evaluation period

   Run summary:
     BT_2024_01: Simulates forecasting from Jan 2024 with 2 years of history (Jan 2022–Dec 2023)
     BT_2024_06: Simulates forecasting from Jun 2024 with 2 years of history (Jun 2022–May 2024)
     BT_2025_01: Simulates forecasting from Jan 2025 with 1 year of history (Jan 2024–Dec 2024)
                 — Primary UAT run used for dashboard and stakeholder reporting

   All three runs evaluate forecast accuracy through June 2026.
   --------------------------------------------------------------------- */

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_BT_RUNS_v7 AS

SELECT
    'BT_2024_01' AS run_id,
    TO_DATE('2024-01-01') AS jump_off_month,
    2 AS lookback_years,

    DATEADD(year, -2, TO_DATE('2024-01-01')) AS history_start_dt,
    DATEADD(day, -1, TO_DATE('2024-01-01')) AS history_end_dt,

    ADD_MONTHS(TO_DATE('2024-01-01'), -1) AS anchor_month,

    TO_DATE('2024-01-01') AS forecast_start_month,
    TO_DATE('2026-07-01') AS forecast_end_month

UNION ALL

SELECT
    'BT_2024_06' AS run_id,
    TO_DATE('2024-06-01') AS jump_off_month,
    2 AS lookback_years,

    DATEADD(year, -2, TO_DATE('2024-06-01')) AS history_start_dt,
    DATEADD(day, -1, TO_DATE('2024-06-01')) AS history_end_dt,

    ADD_MONTHS(TO_DATE('2024-06-01'), -1) AS anchor_month,

    TO_DATE('2024-06-01') AS forecast_start_month,
    TO_DATE('2026-07-01') AS forecast_end_month

UNION ALL

SELECT
    'BT_2025_01' AS run_id,
    TO_DATE('2025-01-01') AS jump_off_month,
    1 AS lookback_years,

    DATEADD(year, -1, TO_DATE('2025-01-01')) AS history_start_dt,
    DATEADD(day, -1, TO_DATE('2025-01-01')) AS history_end_dt,

    ADD_MONTHS(TO_DATE('2025-01-01'), -1) AS anchor_month,

    TO_DATE('2025-01-01') AS forecast_start_month,
    TO_DATE('2026-07-01') AS forecast_end_month
;


-- select * from  uspd_analytics_den.analytics_gold.BUYSIDE_BT_TXN_BASE_v7  order by mtrl_num, month_start_dt limit 1000

-- select * from  uspd_analytics_den.analytics_gold.BUYSIDE_BT_TXN_BASE_v7 where usa_patent_expiry is not null  order by mtrl_num, month_start_dt limit 1000

/* ---------------------------------------------------------------------
   STEP 1: CLEAN TRANSACTION BASE WITH ATTRIBUTES
   ---------------------------------------------------------------------

   Purpose:
     Build the foundational transaction-level dataset used throughout the
     pipeline. Pulls pharma profitability data from COPA (vw_pharma_profitability_actuals_fpa),
     applies all row-level exclusions, and enriches each row with product
     attributes from multiple reference tables.

   Data range: Jan 2022 through Jun 2026

   Row-level exclusions applied here:
     - Returns (BILL_TYPE_CD = 'ZPCR') excluded
     - Inactive materials (ITM_CTVTY_CDE != 'A') excluded
     - Non-pharma business types (BUS_TYPE_CD IN 18, 19, 20) excluded
     - OTC and Gx OTHER categories filtered in base_in_scope CTE
     - Companies other than 8545 (MPB) and 8000 (core pharma) excluded
     - Negative WAC rows are retained here (excluded where needed downstream)

   Sign convention correction:
     COPA stores BUY_PROFIT, FFS, VCD, RDC, NRGP as negative values.
     Each is multiplied by -1 here to convert to positive dollar amounts.

   Attribute joins:
     - mfr     — Manufacturer name from t_iw_em_item (deduplicated to one row per vendor)
     - ahfs    — Therapeutic class description from t_ahfs_thera_cls
     - vstx    — Therapeutic class, sell description, and product family from t_dm_vstx_item
     - item_dedup — NDC number from dim_item_curr (one NDC per material)
     - ndc     — Brand name from t_ndc (fallback for product family when vstx is missing)
     - ep      — US patent expiry date from v_product_attribute_odin
     - wac_decrease_ids — Historical WAC decrease flag from pre-processing step

   Product family resolution:
     PRODUCT_FAMILY = COALESCE(vstx.VSTX_PRODUCT_FAMILY, ndc.BRND_NAM, 'UNKNOWN') (uppercased)

   Customer product category (CUST_PROD_CATEGORY):
     Classifies each transaction into business segments: GLP-1, BIOSIMS, VAX,
     APOLLO, OTC, VENDOR CONTRACT, DROP SHIP, MPB Plasma, MPB Specialty, Gx OTHER, BX.
     OTC and Gx OTHER are excluded from the forecast scope.

   Note: The mtrl_attr join was removed in a prior fix to prevent duplicate rows
   that arose from joining on the stripped (leading-zero-removed) material key.
--------------------------------------------------------------------- */

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_BT_TXN_BASE_v7 AS

/*
   CTE: wac_decrease_ids
   Pull the pre-built WAC decrease flag table and aggregate source labels
   into a pipe-delimited string. One row per material number.
   This is left-joined at the end of Step 1 to attach the decrease flag.
*/
WITH wac_decrease_ids AS (

    SELECT
        CAST(MTRL_NUM AS STRING) AS MTRL_NUM,

        CONCAT_WS(
            '|',
            ARRAY_SORT(
                COLLECT_SET(COALESCE(WAC_Decrease_Src, 'UNKNOWN'))
            )
        ) AS WAC_Decrease_Src

    FROM uspd_analytics_den.analytics_gold.stg_buyside_wac_decrease_ids_v1

    GROUP BY
        CAST(MTRL_NUM AS STRING)

),

/*
   CTE: mfr
   Deduplicate manufacturer names from the item master (t_iw_em_item).
   Prefer non-null, non-empty names. One row per vendor ID (zero-padded to 10 digits).
*/
mfr AS (

    SELECT
        VENDOR_ID,
        MANUFACTURER_NAME

    FROM (

        SELECT
            LPAD(CAST(SPLR_ACCT_ID AS STRING), 10, '0') AS VENDOR_ID,
            SPLR_ACCT_NAM AS MANUFACTURER_NAME,

            ROW_NUMBER() OVER (
                PARTITION BY LPAD(CAST(SPLR_ACCT_ID AS STRING), 10, '0')
                ORDER BY
                    CASE
                        WHEN SPLR_ACCT_NAM IS NOT NULL
                         AND TRIM(SPLR_ACCT_NAM) <> ''
                            THEN 0
                        ELSE 1
                    END,
                    SPLR_ACCT_NAM
            ) AS rn

        FROM uspd_dealpricing_snowflake.rpt.t_iw_em_item

        WHERE SPLR_ACCT_ID IS NOT NULL
          AND ITEM_ACTVY_CD = 'A'

    ) x

    WHERE rn = 1

),

/*
   CTE: ahfs
   Deduplicate AHFS therapeutic class descriptions (t_ahfs_thera_cls).
   Takes the most recently updated record per cleaned therapeutic class code.
   One row per THERA_CLS_CD_CLEAN.
*/
ahfs AS (

    SELECT
        THERA_CLS_CD_CLEAN,
        THERA_CLS_DSCR

    FROM (

        SELECT
            NULLIF(TRIM(CAST(THERA_CLS_CD AS STRING)), '') AS THERA_CLS_CD_CLEAN,
            THERA_CLS_DSCR,

            ROW_NUMBER() OVER (
                PARTITION BY NULLIF(TRIM(CAST(THERA_CLS_CD AS STRING)), '')
                ORDER BY UPDT_DTS DESC
            ) AS rn

        FROM uspd_dealpricing_snowflake.rpt.t_ahfs_thera_cls

    ) x

    WHERE rn = 1

),

/*
   CTE: vstx
   Deduplicate product family, therapeutic class, and sell description
   from the VSTX item master (t_dm_vstx_item). Strips leading zeros from
   the material number to allow joining on MTRL_NUM_KEY (stripped key).
   Prefers rows with a non-null product family. One row per material.
*/
vstx AS (

    SELECT
        MTRL_NUM_KEY,
        THERAPEUTIC_CLASS,
        SELL_DSCR,
        VSTX_PRODUCT_FAMILY

    FROM (

        SELECT
            REGEXP_REPLACE(CAST(EM_ITEM_NUM AS STRING), '^0+', '') AS MTRL_NUM_KEY,
            THERAPEUTIC_CLASS,
            SELL_DSCR,
            ATWRT_PROD_FAMILY AS VSTX_PRODUCT_FAMILY,

            ROW_NUMBER() OVER (
                PARTITION BY REGEXP_REPLACE(CAST(EM_ITEM_NUM AS STRING), '^0+', '')
                ORDER BY
                    CASE
                        WHEN ATWRT_PROD_FAMILY IS NOT NULL
                         AND TRIM(ATWRT_PROD_FAMILY) <> ''
                            THEN 0
                        ELSE 1
                    END,
                    EM_ITEM_NUM
            ) AS rn

        FROM uspd_dealpricing_snowflake.rpt.t_dm_vstx_item

        WHERE EM_ITEM_NUM IS NOT NULL

    ) x

    WHERE rn = 1

),

/*
   CTE: item_dedup
   Deduplicate NDC numbers from the current item dimension (dim_item_curr).
   Prefers rows where NDC_NUM is not null. One row per EM_ITEM_NUM (= material).
   Used to attach the NDC number to each transaction row via the material number.
*/
item_dedup AS (

    SELECT
        EM_ITEM_NUM,
        CAST(NDC_NUM AS STRING) AS NDC_NUM

    FROM (

        SELECT
            EM_ITEM_NUM,
            NDC_NUM,

            ROW_NUMBER() OVER (
                PARTITION BY EM_ITEM_NUM
                ORDER BY
                    CASE
                        WHEN NDC_NUM IS NOT NULL THEN 0
                        ELSE 1
                    END,
                    NDC_NUM
            ) AS rn

        FROM uspd_dealpricing_snowflake.edwrpt.dim_item_curr

        WHERE EM_ITEM_NUM IS NOT NULL

    ) x

    WHERE rn = 1

),

/*
   CTE: ndc
   Deduplicate brand names from the NDC reference table (t_ndc).
   Used as a fallback for PRODUCT_FAMILY when no VSTX product family is available.
   One row per NDC number.
*/
ndc AS (

    SELECT
        NDC_NUM,
        BRND_NAM

    FROM (

        SELECT
            CAST(NDC_NUM AS STRING) AS NDC_NUM,
            BRND_NAM,

            ROW_NUMBER() OVER (
                PARTITION BY CAST(NDC_NUM AS STRING)
                ORDER BY
                    CASE
                        WHEN BRND_NAM IS NOT NULL
                         AND TRIM(BRND_NAM) <> ''
                            THEN 0
                        ELSE 1
                    END,
                    BRND_NAM
            ) AS rn

        FROM uspd_dealpricing_snowflake.rpt.t_ndc

        WHERE NDC_NUM IS NOT NULL

    ) x

    WHERE rn = 1

),

/*
   CTE: ep
   Pull the earliest US patent expiry date per product family from the ODIN
   product attribute view. Used to flag upcoming or past genericization events
   that may affect buy-profit rate stability. One row per product family.
*/
ep AS (

    SELECT
        PRODUCT_FAMILY,
        MIN(usa_patent_expiry) AS usa_patent_expiry

    FROM (

        SELECT
            UPPER(TRIM(product)) AS PRODUCT_FAMILY,
            usa_patent_expiry

        FROM uspd_analytics_den.analytics_gold.v_product_attribute_odin

        WHERE usa_patent_expiry IS NOT NULL
          AND product IS NOT NULL
          AND TRIM(product) <> ''

    ) x

    GROUP BY
        PRODUCT_FAMILY

),

/*
   CTE: base_raw
   Core transaction pull from the COPA pharma profitability view.
   Applies company, date range, business type, and item activity filters.
   Joins the material master for item attributes and item_dedup for NDC.
   Computes CUST_PROD_CATEGORY (GLP-1, BIOSIMS, VAX, APOLLO, DROP SHIP, etc.).
   Flips sign on all profit/discount fields from COPA's negative convention
   to positive dollar values: BUY_PROFIT, FFS, VCD, RDC, NRGP.
   Note: Negative WAC rows are NOT excluded here — they are handled downstream.
*/
base_raw AS (

    SELECT
        t_copa.BUSINESS_UNIT,
        CAST(t_copa.MTRL_NUM AS STRING) AS MTRL_NUM,
        REGEXP_REPLACE(CAST(t_copa.MTRL_NUM AS STRING), '^0+', '') AS MTRL_NUM_KEY,

        CAST(item.NDC_NUM AS STRING) AS NDC_NUM,

        mtrl.MTRL_NME_NVGTON,
        mtrl.ITM_CTVTY_CDE,

        mtrl.VENDOR,
        LPAD(CAST(mtrl.VENDOR AS STRING), 10, '0') AS VENDOR_ID_KEY,

        NULLIF(TRIM(CAST(mtrl.THRPTC_CLSS_CDE AS STRING)), '') AS THERA_CLS_CD_CLEAN,

        t_copa.BILL_TYPE_CD,
        t_copa.POST_DT,
        DATE_TRUNC('month', t_copa.POST_DT) AS MONTH_START_DT,

        CASE
            WHEN t_copa.cmpny_cd = '8545' THEN
                CASE
                    WHEN t_copa.PROD_HIER_1_NUM IN ('85451') THEN 'MPB Plasma'
                    ELSE 'MPB Specialty'
                END

            WHEN t_copa.PROD_HIER_1_NUM IN ('00030', '00050')
             AND t_copa.sls_ctgry_cd NOT IN ('200', '250', '300', '400', '410', '500', '510')
                THEN 'OTC'

            WHEN t_copa.PROD_HIER_1_NUM = '00020'
             AND t_copa.cmpny_cd <> '8545'
                THEN CASE
                    WHEN t_copa.sls_ctgry_cd IN ('410', '510') THEN 'VENDOR CONTRACT'
                    ELSE 'Gx OTHER'
                END

            WHEN t_copa.SLS_CTGRY_CD IN (
                '102','103','106','107','112','116','122','123',
                '701','703','711','806','807','816'
            ) THEN 'DROP SHIP'

            WHEN t_copa.MTRL_GRP2_CD = 'W2' THEN 'GLP-1'
            WHEN t_copa.MTRL_GRP2_CD IN ('R1','R2') THEN 'BIOSIMS'
            WHEN t_copa.MTRL_GRP2_CD IN ('v2','V2') THEN 'VAX'
            WHEN t_copa.MTRL_GRP2_CD IN ('S1','S3','S4','S5','S6') THEN 'APOLLO'
            ELSE 'BX'
        END AS CUST_PROD_CATEGORY,

        CAST(t_copa.WAC AS DOUBLE) AS WAC,
        CAST(t_copa.BUY_PROFIT AS DOUBLE) * -1 AS BUY_PROFIT,
        CAST(t_copa.FFS AS DOUBLE) * -1 AS FFS_ACTUAL_FIELD,
        CAST(t_copa.VEND_DISC AS DOUBLE) * -1 AS VCD,
        CAST(t_copa.NET_RDC_FEES AS DOUBLE) * -1 AS RDC,
        CAST(t_copa.TOTAL_NRGP AS DOUBLE) * -1 AS NRGP

    FROM fdp_prod.psas_fdp_usp_gold.vw_pharma_profitability_actuals_fpa t_copa

    LEFT JOIN fdp_prod.psas_fdp_all_gold.vw_q_material_pharma_bw mtrl
        ON t_copa.MTRL_NUM = mtrl.MATERIAL
       AND mtrl.CURR_FLG = 'Y'

    LEFT JOIN item_dedup item
        ON CAST(t_copa.MTRL_NUM AS INT) = item.EM_ITEM_NUM

    WHERE
        t_copa.cmpny_cd IN ('8545','8000')
        AND t_copa.POST_DT BETWEEN '2022-01-01' AND '2026-07-31'
        AND t_copa.BUS_TYPE_CD NOT IN ('18','19','20')
        AND mtrl.ITM_CTVTY_CDE = 'A'
        AND t_copa.MTRL_NUM IS NOT NULL

        -- Keep null WAC because Buy Profit can exist where WAC is null.
        -- Exclude only negative WAC.
        -- AND (
        --         CAST(t_copa.WAC AS DOUBLE) IS NULL
        --      OR CAST(t_copa.WAC AS DOUBLE) >= 0
        --     )

        -- Keep this enabled if returns should be excluded from modeling.
        -- If you need to match Kathleen's raw COPA QC exactly, temporarily comment this line.
        AND COALESCE(t_copa.BILL_TYPE_CD, '') <> 'ZPCR'

),

/*
   CTE: base_in_scope
   Apply product category scope filter. Removes OTC and Gx OTHER products
   from the forecast universe, as these categories are not managed under the
   buyside rate model. All other categories (BX, GLP-1, BIOSIMS, VAX, APOLLO,
   DROP SHIP, MPB) are retained.
*/
base_in_scope AS (

    SELECT
        BUSINESS_UNIT,
        MTRL_NUM,
        MTRL_NUM_KEY,
        NDC_NUM,
        MTRL_NME_NVGTON,
        ITM_CTVTY_CDE,
        VENDOR,
        VENDOR_ID_KEY,
        THERA_CLS_CD_CLEAN,
        BILL_TYPE_CD,
        POST_DT,
        MONTH_START_DT,
        CUST_PROD_CATEGORY,
        WAC,
        BUY_PROFIT,
        FFS_ACTUAL_FIELD,
        VCD,
        RDC,
        NRGP

    FROM base_raw

    WHERE CUST_PROD_CATEGORY NOT IN ('OTC','Gx OTHER')

),

/*
   CTE: with_attrs
   Enrich each in-scope transaction row with product attributes by joining
   the reference CTEs above (mfr, ahfs, vstx, ndc). Adds:
     - MANUFACTURER_ID / MANUFACTURER_NAME
     - THERA_CLS_DSCR (AHFS description)
     - THERAPEUTIC_CLASS and SELL_DSCR (from VSTX)
     - PRODUCT_FAMILY (VSTX family, falling back to brand name, then 'UNKNOWN')
   Also computes match diagnostic flags (has_vstx_match, has_manufacturer_match, etc.)
   for QC purposes.
*/
with_attrs AS (

    SELECT
        b.BUSINESS_UNIT,
        b.MTRL_NUM,
        b.MTRL_NUM_KEY,
        b.NDC_NUM,
        b.MTRL_NME_NVGTON,
        b.ITM_CTVTY_CDE,
        b.VENDOR,
        b.VENDOR_ID_KEY,
        b.THERA_CLS_CD_CLEAN,
        b.BILL_TYPE_CD,
        b.POST_DT,
        b.MONTH_START_DT,
        b.CUST_PROD_CATEGORY,
        b.WAC,
        b.BUY_PROFIT,
        b.FFS_ACTUAL_FIELD,
        b.VCD,
        b.RDC,
        b.NRGP,

        mfr.VENDOR_ID AS MANUFACTURER_ID,
        mfr.MANUFACTURER_NAME,

        ahfs.THERA_CLS_DSCR,

        vstx.THERAPEUTIC_CLASS,
        vstx.SELL_DSCR,

        UPPER(
            COALESCE(
                NULLIF(TRIM(vstx.VSTX_PRODUCT_FAMILY), ''),
                NULLIF(TRIM(ndc.BRND_NAM), ''),
                'UNKNOWN'
            )
        ) AS PRODUCT_FAMILY,

        1 AS has_material_match,

        CASE
            WHEN vstx.MTRL_NUM_KEY IS NOT NULL THEN 1
            ELSE 0
        END AS has_vstx_match,

        CASE
            WHEN mfr.MANUFACTURER_NAME IS NOT NULL THEN 1
            ELSE 0
        END AS has_manufacturer_match,

        CASE
            WHEN ahfs.THERA_CLS_DSCR IS NOT NULL THEN 1
            ELSE 0
        END AS has_ahfs_match,

        CASE
            WHEN vstx.VSTX_PRODUCT_FAMILY IS NOT NULL THEN 1
            ELSE 0
        END AS has_product_family_match,

        CASE
            WHEN ndc.BRND_NAM IS NOT NULL THEN 1
            ELSE 0
        END AS has_brand_match

    FROM base_in_scope b

    LEFT JOIN mfr
        ON b.VENDOR_ID_KEY = mfr.VENDOR_ID

    LEFT JOIN ahfs
        ON b.THERA_CLS_CD_CLEAN = ahfs.THERA_CLS_CD_CLEAN

    LEFT JOIN vstx
        ON b.MTRL_NUM_KEY = vstx.MTRL_NUM_KEY

    LEFT JOIN ndc
        ON b.NDC_NUM = ndc.NDC_NUM

)

SELECT
    a.BUSINESS_UNIT,
    a.MTRL_NUM,
    a.MTRL_NUM_KEY,
    a.NDC_NUM,
    a.MTRL_NME_NVGTON,
    a.ITM_CTVTY_CDE,
    a.VENDOR,
    a.VENDOR_ID_KEY,
    a.THERA_CLS_CD_CLEAN,
    a.BILL_TYPE_CD,
    a.POST_DT,
    a.MONTH_START_DT,
    a.CUST_PROD_CATEGORY,

    a.WAC,
    a.BUY_PROFIT,
    a.FFS_ACTUAL_FIELD,
    a.VCD,
    a.RDC,
    a.NRGP,

    a.MANUFACTURER_ID,
    a.MANUFACTURER_NAME,

    a.THERA_CLS_DSCR,
    a.THERAPEUTIC_CLASS,
    a.SELL_DSCR,
    a.PRODUCT_FAMILY,

    ep.usa_patent_expiry,

    CASE
        WHEN wd.MTRL_NUM IS NOT NULL THEN 1
        ELSE 0
    END AS historical_wac_decrease_flag,

    wd.WAC_Decrease_Src,

    a.has_material_match,
    a.has_vstx_match,
    a.has_manufacturer_match,
    a.has_ahfs_match,
    a.has_product_family_match,
    a.has_brand_match

FROM with_attrs a

LEFT JOIN ep
    ON a.PRODUCT_FAMILY = ep.PRODUCT_FAMILY

LEFT JOIN wac_decrease_ids wd
    ON a.MTRL_NUM = wd.MTRL_NUM;


--Abilify
-- select * 
-- from uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_ACTUALS_v7 
-- where MTRL_NUM = '000000000003418068'
-- order by 
-- MONTH_START_DT;


--Freestyle
-- select * 
-- from uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_ACTUALS_v7 
-- where MTRL_NUM = '000000000002967800'
-- order by 
-- MONTH_START_DT;



/* ---------------------------------------------------------------------
   STEP 2: MONTHLY ACTUALS WITH RATE FIELDS
   ---------------------------------------------------------------------

   Purpose:
     Aggregate the transaction base to one row per material / NDC / month.
     Sum dollar fields (WAC, BUY_PROFIT, FFS, VCD, RDC, NRGP) across all
     daily transactions in the same month, and compute monthly rate fields.

   Rate fields computed:
     BUY_PROFIT_RATE  = BUY_PROFIT / WAC (only when WAC > 0)
     FFS_RATE         = FFS / WAC
     VCD_RATE         = VCD / WAC
     RDC_RATE         = RDC / WAC
     OTHER_BUYSIDE    = BUY_PROFIT - FFS - VCD - RDC
     OTHER_BUYSIDE_RATE = OTHER_BUYSIDE / WAC

   Note:
     Attribute fields (product family, manufacturer, etc.) are MAX'd across
     the month since they should be consistent within a material. The COALESCE
     on dollar fields replaces NULLs with 0 before aggregation.
--------------------------------------------------------------------- */

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_ACTUALS_v7 AS

SELECT
    MTRL_NUM,
    NDC_NUM,
    MTRL_NME_NVGTON,
    MONTH_START_DT,

    MAX(CUST_PROD_CATEGORY) AS CUST_PROD_CATEGORY,

    MAX(MANUFACTURER_ID) AS MANUFACTURER_ID,
    MAX(MANUFACTURER_NAME) AS MANUFACTURER_NAME,

    MAX(THERA_CLS_CD_CLEAN) AS THERA_CLS_CD_CLEAN,
    MAX(THERA_CLS_DSCR) AS THERA_CLS_DSCR,
    MAX(THERAPEUTIC_CLASS) AS THERAPEUTIC_CLASS,

    MAX(PRODUCT_FAMILY) AS PRODUCT_FAMILY,
    MAX(SELL_DSCR) AS SELL_DSCR,
    MAX(usa_patent_expiry) AS usa_patent_expiry,

    MAX(historical_wac_decrease_flag) AS historical_wac_decrease_flag,
    MAX(WAC_Decrease_Src) AS WAC_Decrease_Src,

    SUM(COALESCE(WAC, 0)) AS WAC,
    SUM(COALESCE(BUY_PROFIT, 0)) AS BUY_PROFIT,
    SUM(COALESCE(FFS_ACTUAL_FIELD, 0)) AS FFS,
    SUM(COALESCE(VCD, 0)) AS VCD,
    SUM(COALESCE(RDC, 0)) AS RDC,
    SUM(COALESCE(NRGP, 0)) AS NRGP,

    SUM(COALESCE(BUY_PROFIT, 0))
      - SUM(COALESCE(FFS_ACTUAL_FIELD, 0))
      - SUM(COALESCE(VCD, 0))
      - SUM(COALESCE(RDC, 0)) AS OTHER_BUYSIDE,

    SUM(COALESCE(BUY_PROFIT, 0))
      - SUM(COALESCE(FFS_ACTUAL_FIELD, 0))
      - SUM(COALESCE(VCD, 0))
      - SUM(COALESCE(RDC, 0))
      - SUM(COALESCE(NRGP, 0)) AS OTHER_BUY_PROFIT_AFTER_NRGP,

    CASE
        WHEN SUM(COALESCE(WAC, 0)) > 0
        THEN SUM(COALESCE(BUY_PROFIT, 0)) / SUM(COALESCE(WAC, 0))
    END AS BUY_PROFIT_RATE,

    CASE
        WHEN SUM(COALESCE(WAC, 0)) > 0
        THEN SUM(COALESCE(FFS_ACTUAL_FIELD, 0)) / SUM(COALESCE(WAC, 0))
    END AS FFS_RATE,

    CASE
        WHEN SUM(COALESCE(WAC, 0)) > 0
        THEN SUM(COALESCE(VCD, 0)) / SUM(COALESCE(WAC, 0))
    END AS VCD_RATE,

    CASE
        WHEN SUM(COALESCE(WAC, 0)) > 0
        THEN SUM(COALESCE(RDC, 0)) / SUM(COALESCE(WAC, 0))
    END AS RDC_RATE,

    CASE
        WHEN SUM(COALESCE(WAC, 0)) > 0
        THEN (
            SUM(COALESCE(BUY_PROFIT, 0))
          - SUM(COALESCE(FFS_ACTUAL_FIELD, 0))
          - SUM(COALESCE(VCD, 0))
          - SUM(COALESCE(RDC, 0))
        ) / SUM(COALESCE(WAC, 0))
    END AS OTHER_BUYSIDE_RATE

FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_TXN_BASE_v7

GROUP BY
    MTRL_NUM,
    NDC_NUM,
    MTRL_NME_NVGTON,
    MONTH_START_DT;



/* ---------------------------------------------------------------------
   STEP 3: CALENDAR-SCAFFOLDED MONTHLY PANEL
   ---------------------------------------------------------------------

   Purpose:
     Create one row per material / NDC / month.

   Important fix:
     Some materials can appear under multiple CUST_PROD_CATEGORY values
     across history, for example:

       BX
       APOLLO
       DROP SHIP

     The model forecast grain is material / NDC, not material / NDC /
     CUST_PROD_CATEGORY. Therefore, Step 3 must consolidate all customer
     product categories into one pipe-delimited field before Step 4A
     calculates rolling windows.

   Why this fix belongs here:
     Step 4A uses window functions partitioned by:

       MTRL_NUM, NDC_NUM

     If Step 3 has duplicate material / NDC / month rows, Step 4A creates
     duplicate and inconsistent rolling rates. Fixing the panel before
     rolling calculations prevents duplicate parameter rows downstream.

--------------------------------------------------------------------- */


-- select * 
-- from uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_PANEL_v7 
-- where MTRL_NUM = '000000000003418068';

-- select mtrl_num, mtrl_nme_nvgton, usa_patent_expiry, month_start_dt, wac, buy_profit, buy_profit_rate
-- from uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_PANEL_v7 
-- where MTRL_NUM = '000000000003418068' 
-- order by month_Start_dt;

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_PANEL_v7 AS

/*
   CTEs used in Step 3:

   monthly_actuals_dedup — Re-aggregates BUYSIDE_BT_MONTHLY_ACTUALS to the
     MTRL_NUM + NDC_NUM + MONTH_START_DT grain (collapsing any residual
     CUST_PROD_CATEGORY variation within a month into a single row).
     CUST_PROD_CATEGORY values are collected into a pipe-delimited string
     so no rows are lost while eliminating the duplicate.

   calendar_months — Generates a complete sequence of monthly dates from
     Jan 2022 through Jun 2026. Used as the spine for the CROSS JOIN that
     ensures every material appears for every month.

   materials — Collapses each material/NDC to a single attribute row
     (taking MAX for most fields, COLLECT_SET for CUST_PROD_CATEGORY)
     so the panel has stable attributes independent of which months
     had transactions.

   panel — Produces the full Cartesian product of materials × calendar months.
     Every material will have one row for every month in the date range,
     regardless of observed activity.

   The final SELECT left-joins monthly_actuals_dedup onto the panel.
   Months with no transactions receive zero-filled dollar fields and
   observed_month_flag = 0.
*/
WITH monthly_actuals_dedup AS (

    SELECT
        MTRL_NUM,
        NDC_NUM,
        MONTH_START_DT,

        MAX(MTRL_NME_NVGTON) AS MTRL_NME_NVGTON,

        CONCAT_WS(
            '|',
            ARRAY_SORT(
                COLLECT_SET(CUST_PROD_CATEGORY)
            )
        ) AS CUST_PROD_CATEGORY,

        MAX(MANUFACTURER_ID) AS MANUFACTURER_ID,
        MAX(MANUFACTURER_NAME) AS MANUFACTURER_NAME,

        MAX(THERA_CLS_CD_CLEAN) AS THERA_CLS_CD_CLEAN,
        MAX(THERA_CLS_DSCR) AS THERA_CLS_DSCR,
        MAX(THERAPEUTIC_CLASS) AS THERAPEUTIC_CLASS,

        MAX(PRODUCT_FAMILY) AS PRODUCT_FAMILY,
        MAX(SELL_DSCR) AS SELL_DSCR,
        MAX(usa_patent_expiry) AS usa_patent_expiry,

        MAX(historical_wac_decrease_flag) AS historical_wac_decrease_flag,
        MAX(WAC_Decrease_Src) AS WAC_Decrease_Src,

        SUM(COALESCE(WAC, 0)) AS WAC,
        SUM(COALESCE(BUY_PROFIT, 0)) AS BUY_PROFIT,
        SUM(COALESCE(FFS, 0)) AS FFS,
        SUM(COALESCE(VCD, 0)) AS VCD,
        SUM(COALESCE(RDC, 0)) AS RDC,
        SUM(COALESCE(NRGP, 0)) AS NRGP,

        SUM(COALESCE(OTHER_BUYSIDE, 0)) AS OTHER_BUYSIDE,
        SUM(COALESCE(OTHER_BUY_PROFIT_AFTER_NRGP, 0)) AS OTHER_BUY_PROFIT_AFTER_NRGP,

        CASE
            WHEN SUM(COALESCE(WAC, 0)) > 0
            THEN SUM(COALESCE(BUY_PROFIT, 0)) / SUM(COALESCE(WAC, 0))
        END AS BUY_PROFIT_RATE,

        CASE
            WHEN SUM(COALESCE(WAC, 0)) > 0
            THEN SUM(COALESCE(FFS, 0)) / SUM(COALESCE(WAC, 0))
        END AS FFS_RATE,

        CASE
            WHEN SUM(COALESCE(WAC, 0)) > 0
            THEN SUM(COALESCE(VCD, 0)) / SUM(COALESCE(WAC, 0))
        END AS VCD_RATE,

        CASE
            WHEN SUM(COALESCE(WAC, 0)) > 0
            THEN SUM(COALESCE(RDC, 0)) / SUM(COALESCE(WAC, 0))
        END AS RDC_RATE,

        CASE
            WHEN SUM(COALESCE(WAC, 0)) > 0
            THEN SUM(COALESCE(OTHER_BUYSIDE, 0)) / SUM(COALESCE(WAC, 0))
        END AS OTHER_BUYSIDE_RATE

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_ACTUALS_v7

    GROUP BY
        MTRL_NUM,
        NDC_NUM,
        MONTH_START_DT

),

calendar_months AS (

    SELECT
        EXPLODE(
            SEQUENCE(
                TO_DATE('2022-01-01'),
                TO_DATE('2026-07-01'),
                INTERVAL 1 MONTH
            )
        ) AS MONTH_START_DT

),

materials AS (

    SELECT
        MTRL_NUM,
        NDC_NUM,

        MAX(MTRL_NME_NVGTON) AS MTRL_NME_NVGTON,

        CONCAT_WS(
            '|',
            ARRAY_SORT(
                COLLECT_SET(CUST_PROD_CATEGORY)
            )
        ) AS CUST_PROD_CATEGORY,

        MAX(MANUFACTURER_ID) AS MANUFACTURER_ID,
        MAX(MANUFACTURER_NAME) AS MANUFACTURER_NAME,

        MAX(THERA_CLS_CD_CLEAN) AS THERA_CLS_CD_CLEAN,
        MAX(THERA_CLS_DSCR) AS THERA_CLS_DSCR,
        MAX(THERAPEUTIC_CLASS) AS THERAPEUTIC_CLASS,

        MAX(PRODUCT_FAMILY) AS PRODUCT_FAMILY,
        MAX(SELL_DSCR) AS SELL_DSCR,
        MAX(usa_patent_expiry) AS usa_patent_expiry,

        MAX(historical_wac_decrease_flag) AS historical_wac_decrease_flag,
        MAX(WAC_Decrease_Src) AS WAC_Decrease_Src

    FROM monthly_actuals_dedup

    GROUP BY
        MTRL_NUM,
        NDC_NUM

),

panel AS (

    SELECT
        m.MTRL_NUM,
        m.NDC_NUM,
        m.MTRL_NME_NVGTON,
        m.CUST_PROD_CATEGORY,

        m.MANUFACTURER_ID,
        m.MANUFACTURER_NAME,

        m.THERA_CLS_CD_CLEAN,
        m.THERA_CLS_DSCR,
        m.THERAPEUTIC_CLASS,

        m.PRODUCT_FAMILY,
        m.SELL_DSCR,
        m.usa_patent_expiry,

        m.historical_wac_decrease_flag,
        m.WAC_Decrease_Src,

        c.MONTH_START_DT

    FROM materials m

    CROSS JOIN calendar_months c

)

SELECT
    p.MTRL_NUM,
    p.NDC_NUM,
    p.MTRL_NME_NVGTON,
    p.CUST_PROD_CATEGORY,

    p.MANUFACTURER_ID,
    p.MANUFACTURER_NAME,

    p.THERA_CLS_CD_CLEAN,
    p.THERA_CLS_DSCR,
    p.THERAPEUTIC_CLASS,

    p.PRODUCT_FAMILY,
    p.SELL_DSCR,
    p.usa_patent_expiry,

    p.historical_wac_decrease_flag,
    p.WAC_Decrease_Src,

    p.MONTH_START_DT,

    COALESCE(a.WAC, 0) AS WAC,
    COALESCE(a.BUY_PROFIT, 0) AS BUY_PROFIT,
    COALESCE(a.FFS, 0) AS FFS,
    COALESCE(a.VCD, 0) AS VCD,
    COALESCE(a.RDC, 0) AS RDC,
    COALESCE(a.NRGP, 0) AS NRGP,
    COALESCE(a.OTHER_BUYSIDE, 0) AS OTHER_BUYSIDE,
    COALESCE(a.OTHER_BUY_PROFIT_AFTER_NRGP, 0) AS OTHER_BUY_PROFIT_AFTER_NRGP,

    a.BUY_PROFIT_RATE,
    a.FFS_RATE,
    a.VCD_RATE,
    a.RDC_RATE,
    a.OTHER_BUYSIDE_RATE,

    CASE
        WHEN a.MTRL_NUM IS NOT NULL
            THEN 1
        ELSE 0
    END AS observed_month_flag

FROM panel p

LEFT JOIN monthly_actuals_dedup a
    ON p.MTRL_NUM = a.MTRL_NUM
   AND p.NDC_NUM = a.NDC_NUM
   AND p.MONTH_START_DT = a.MONTH_START_DT;



-- select * 
-- from uspd_analytics_den.analytics_gold.BUYSIDE_BT_ROLLING12_ACTUALS_v7 
-- where MTRL_NUM = '000000000003418068';

-- select mtrl_num, mtrl_nme_nvgton, usa_patent_expiry, month_start_dt, wac, buy_profit, buy_profit/wac as buy_rate,  rolling_12m_wac, rolling_12m_buy_profit, buy_profit_rate_12m
-- from uspd_analytics_den.analytics_gold.BUYSIDE_BT_ROLLING12_ACTUALS_v7 
-- where MTRL_NUM = '000000000003418068' 
-- order by month_Start_dt;



/* ---------------------------------------------------------------------
   STEP 4A: ROLLING 12-MONTH ACTUAL RATES
   ---------------------------------------------------------------------

   Purpose:
     For each material/NDC and each calendar month, compute the sum of
     WAC and profit metrics over the prior 12 months (ROWS BETWEEN 12
     PRECEDING AND 1 PRECEDING — exclusive of the current month).
     Then derive WAC-weighted rate fields from those rolling sums.

   Key design decisions:
     - Rolling window uses the PANEL (all months, including zero-filled
       gaps) as its base, so gaps in activity are correctly reflected in
       rolling sums rather than being silently skipped.
     - observed_months_in_rolling_12m counts only months where a
       transaction actually occurred (observed_month_flag = 1). This
       is used instead of always dividing by 12 when computing the
       average monthly WAC, fixing a sparse-history bug in prior versions.
     - Rate thresholds: rolling_12m_wac >= 100 required before computing
       any rate, to avoid near-zero WAC producing extreme rate values.

   Signal quality flags (appended in the SELECT beyond rolling CTE):
     valid_material_signal_flag     — 1 when >= 6 observed months, WAC >= 100,
                                      and buy_profit_rate is between 0 and 1.
     material_signal_quality_reason — Human-readable explanation of why a
                                      material has or lacks a valid signal.
     invalid_buy_profit_rate_flag   — 1 if rate is negative or > 1 (outside valid range).
     negligible_rolling_12m_wac_flag — 1 if total 12M WAC < $100.
     has_material_12m_history_flag  — 1 if any observed months exist in window.

   These flags are propagated downstream to control fallback selection
   and UAT eligibility.
--------------------------------------------------------------------- */

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_BT_ROLLING12_ACTUALS_v7 AS

WITH rolling AS (
    SELECT
        MTRL_NUM,
        NDC_NUM,
        MTRL_NME_NVGTON,
        CUST_PROD_CATEGORY,

        MANUFACTURER_ID,
        MANUFACTURER_NAME,

        THERA_CLS_CD_CLEAN,
        THERA_CLS_DSCR,
        THERAPEUTIC_CLASS,

        PRODUCT_FAMILY,
        SELL_DSCR,
        usa_patent_expiry,

        historical_wac_decrease_flag,
        WAC_Decrease_Src,

        MONTH_START_DT,

        WAC,
        BUY_PROFIT,
        FFS,
        VCD,
        RDC,
        NRGP,
        OTHER_BUYSIDE,
        OTHER_BUY_PROFIT_AFTER_NRGP,
        observed_month_flag,

        /* Rolling sums */
        SUM(WAC) OVER (
            PARTITION BY MTRL_NUM, NDC_NUM
            ORDER BY MONTH_START_DT
            ROWS BETWEEN 12 PRECEDING AND 1 PRECEDING
        ) AS rolling_12m_wac,

        SUM(BUY_PROFIT) OVER (
            PARTITION BY MTRL_NUM, NDC_NUM
            ORDER BY MONTH_START_DT
            ROWS BETWEEN 12 PRECEDING AND 1 PRECEDING
        ) AS rolling_12m_buy_profit,

        SUM(FFS) OVER (
            PARTITION BY MTRL_NUM, NDC_NUM
            ORDER BY MONTH_START_DT
            ROWS BETWEEN 12 PRECEDING AND 1 PRECEDING
        ) AS rolling_12m_ffs,

        SUM(VCD) OVER (
            PARTITION BY MTRL_NUM, NDC_NUM
            ORDER BY MONTH_START_DT
            ROWS BETWEEN 12 PRECEDING AND 1 PRECEDING
        ) AS rolling_12m_vcd,

        SUM(RDC) OVER (
            PARTITION BY MTRL_NUM, NDC_NUM
            ORDER BY MONTH_START_DT
            ROWS BETWEEN 12 PRECEDING AND 1 PRECEDING
        ) AS rolling_12m_rdc,

        SUM(NRGP) OVER (
            PARTITION BY MTRL_NUM, NDC_NUM
            ORDER BY MONTH_START_DT
            ROWS BETWEEN 12 PRECEDING AND 1 PRECEDING
        ) AS rolling_12m_nrgp,

        SUM(OTHER_BUYSIDE) OVER (
            PARTITION BY MTRL_NUM, NDC_NUM
            ORDER BY MONTH_START_DT
            ROWS BETWEEN 12 PRECEDING AND 1 PRECEDING
        ) AS rolling_12m_other_buyside,

        SUM(observed_month_flag) OVER (
            PARTITION BY MTRL_NUM, NDC_NUM
            ORDER BY MONTH_START_DT
            ROWS BETWEEN 12 PRECEDING AND 1 PRECEDING
        ) AS observed_months_in_rolling_12m

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_PANEL_v7
)

SELECT
    *,

    /*    FIX: Use observed months instead of always dividing by 12 */
    CASE 
        WHEN observed_months_in_rolling_12m > 0 
        THEN rolling_12m_wac / observed_months_in_rolling_12m
    END AS avg_monthly_wac_12m,

    /*    (Optional but very useful for QC) */
    rolling_12m_wac / 12 AS avg_monthly_wac_12m_full_window,

    /* Rates remain unchanged (correct) */
    -- CASE WHEN rolling_12m_wac > 0 THEN rolling_12m_buy_profit / rolling_12m_wac END AS buy_profit_rate_12m,

    CASE
        WHEN rolling_12m_wac >= 100
        THEN rolling_12m_buy_profit / rolling_12m_wac
    END AS buy_profit_rate_12m,

    CASE WHEN rolling_12m_wac >= 100 THEN rolling_12m_ffs / rolling_12m_wac END AS ffs_rate_12m,
    CASE WHEN rolling_12m_wac >= 100 THEN rolling_12m_vcd / rolling_12m_wac END AS vcd_rate_12m,
    CASE WHEN rolling_12m_wac >= 100 THEN rolling_12m_rdc / rolling_12m_wac END AS rdc_rate_12m,
    CASE WHEN rolling_12m_wac >= 100 THEN rolling_12m_other_buyside / rolling_12m_wac END AS other_buyside_rate_12m,

    /* Keep for reference (not used in fallback anymore) */
    CASE 
        WHEN observed_months_in_rolling_12m = 12 THEN 1 
        ELSE 0 
    END AS full_12m_history_flag,

    /*    KEY FLAG (your updated logic) */
    CASE
        WHEN observed_months_in_rolling_12m > 0
        --  AND rolling_12m_wac > 0
        THEN 1 ELSE 0
    END AS has_material_12m_history_flag,

    /*    OPTIONAL: Super useful diagnostic */
    CASE 
        WHEN observed_months_in_rolling_12m = 0 THEN 'NO_HISTORY'
        WHEN observed_months_in_rolling_12m = 1 THEN 'LOW_1_MONTH'
        WHEN observed_months_in_rolling_12m BETWEEN 2 AND 3 THEN 'LOW_2_3_MONTHS'
        WHEN observed_months_in_rolling_12m BETWEEN 4 AND 5 THEN 'MEDIUM_HISTORY'
        ELSE 'HIGH_HISTORY'
    END AS material_history_bucket,

    CASE
        WHEN ABS(rolling_12m_wac) < 100
        THEN 1
        ELSE 0
    END AS negligible_rolling_12m_wac_flag,

    CASE
        WHEN rolling_12m_wac < 0
        THEN 1
        ELSE 0
    END AS negative_rolling_12m_wac_flag,

    -- CASE
    --     WHEN rolling_12m_wac >= 100
    --     AND (rolling_12m_buy_profit / rolling_12m_wac) > 1
    --     THEN 1
    --     ELSE 0
    -- END AS buy_profit_rate_gt_100pct_flag,

    CASE
        WHEN rolling_12m_wac >= 100
        AND (
                (rolling_12m_buy_profit / rolling_12m_wac) < 0
            OR (rolling_12m_buy_profit / rolling_12m_wac) > 1
            )
        THEN 1
        ELSE 0
    END AS invalid_buy_profit_rate_flag,


    CASE
        WHEN observed_months_in_rolling_12m >= 6
        AND rolling_12m_wac >= 100
        AND (rolling_12m_buy_profit / rolling_12m_wac) BETWEEN 0 and 1
        THEN 1
        ELSE 0
    END AS valid_material_signal_flag,

    CASE
        WHEN observed_months_in_rolling_12m < 6
            THEN 'INSUFFICIENT_HISTORY'

        WHEN rolling_12m_wac < 0
            THEN 'NEGATIVE_ROLLING_WAC'

        WHEN ABS(rolling_12m_wac) < 100
            THEN 'NEGLIGIBLE_ROLLING_WAC'
                
        -- WHEN rolling_12m_wac >= 100
        --     AND (rolling_12m_buy_profit / rolling_12m_wac) > 1
        --     THEN 'BUY_PROFIT_RATE_GT_100_PCT'

        WHEN rolling_12m_wac >= 100
        AND (rolling_12m_buy_profit / rolling_12m_wac) < 0
            THEN 'NEGATIVE_BUY_PROFIT_RATE'

        WHEN rolling_12m_wac >= 100
        AND (rolling_12m_buy_profit / rolling_12m_wac) > 1
            THEN 'BUY_PROFIT_RATE_GT_100_PCT'

        WHEN buy_profit_rate_12m IS NULL
            THEN 'NULL_BUY_PROFIT_RATE'

        ELSE 'VALID_SIGNAL'
    END AS material_signal_quality_reason

FROM rolling;



-- select * 
-- from uspd_analytics_den.analytics_gold.BUYSIDE_NEGATIVE_BUYPROFIT_HISTORY_v7 
-- where MTRL_NUM = '000000000003418068';


/* ---------------------------------------------------------------------
   STEP 4B: MATERIALS WITH NEGATIVE BUY PROFIT HISTORY
   ---------------------------------------------------------------------

   Purpose:
     Flag materials that have ever had a negative BUY_PROFIT value at any
     point in the monthly panel history. These materials are excluded from
     fallback rate pools (Steps 6A, 6AA) to prevent corrupted historical
     rates from polluting group-level fallback estimates.

   Note: These materials still receive a forecast — the flag only affects
   whether the material's history is used when computing fallback rates
   for other materials.
--------------------------------------------------------------------- */

CREATE OR REPLACE TABLE
uspd_analytics_den.analytics_gold.BUYSIDE_NEGATIVE_BUYPROFIT_HISTORY_v7 AS

SELECT
    MTRL_NUM,
    NDC_NUM,

    MAX(
        CASE
            WHEN BUY_PROFIT < 0 THEN 1
            ELSE 0
        END
    ) AS has_negative_buy_profit_history_flag

FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_PANEL_v7

GROUP BY
    MTRL_NUM,
    NDC_NUM;




/* ---------------------------------------------------------------------
   STEP 5: DEFINE EVALUATION SCOPES
   ---------------------------------------------------------------------

   Purpose:
     Define the three named evaluation scopes used to control which
     materials are included in accuracy measurement. Each run in Step 0
     is cross-joined with these scopes, producing a separate set of
     parameters and evaluation rows for each combination.

   Scopes:
     ALL_ROWS          — All materials; no exclusions (exclude_wac_decrease_flag = 0)
     ALL_VALID_ROWS    — All materials except those with negative buy-profit history
                         (still uses all WAC, exclude_wac_decrease_flag = 0)
     EXCL_WAC_DECREASE — Excludes materials with historical WAC price decreases
                         and negative buy-profit history (the primary UAT scope)

   The primary reporting scope for stakeholder UAT is EXCL_WAC_DECREASE.
--------------------------------------------------------------------- */

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_SCOPES_v7 AS

SELECT
    'ALL_ROWS' AS eval_scope,
    0 AS exclude_wac_decrease_flag

UNION ALL

SELECT
    'ALL_VALID_ROWS' AS eval_scope,
    0 AS exclude_wac_decrease_flag

UNION ALL

SELECT
    'EXCL_WAC_DECREASE' AS eval_scope,
    1 AS exclude_wac_decrease_flag
;



-- SELECT DISTINCT fallback_level
-- FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_FALLBACK_GROUP_PARAMS_v7
-- ORDER BY 1;


/* ---------------------------------------------------------------------
   STEP 6A: GROUP-LEVEL FALLBACK RATE PARAMETERS
   ---------------------------------------------------------------------

   Purpose:
     Build WAC-weighted fallback rates at the PRODUCT_FAMILY and MANUFACTURER
     levels. These rates are used in Step 6B when a material does not have
     a valid anchor-month material-level rate signal or a carry-forward signal.

   Methodology:
     - Uses rolling 12M actuals as of each run's anchor month (no future leakage).
     - Pools only materials with valid_material_signal_flag = 1 to ensure clean
       rate inputs (excludes negative-buy-profit-history materials and invalid signals).
     - Applies the eval-scope WAC decrease exclusion when exclude_wac_decrease_flag = 1.
     - Rates are WAC-weighted: rate = SUM(dollars) / SUM(WAC) across all eligible
       materials in the group — not a simple average of material rates.
     - Group is eligible as a fallback only when fallback_rolling_12m_wac > 0.

   Fallback levels included:
     1) PRODUCT_FAMILY  — Grouped by product family name
     2) MANUFACTURER    — Grouped by manufacturer ID

   Fallback levels removed from prior versions:
     - THERAPEUTIC_CATEGORY (too broad, poor predictive value)
     - CUST_PROD_CATEGORY   (too broad)
     - OVERALL              (too broad)

   Diagnostic outputs:
     fallback_avg_monthly_wac_12m_full_window — Average WAC assuming full 12M window
     fallback_avg_wac_per_observed_material_month — WAC per observed material-month
       (useful for assessing sparse-history impact on group fallback quality)
--------------------------------------------------------------------- */

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_BT_FALLBACK_GROUP_PARAMS_v7 AS

WITH anchor_base AS (

    SELECT
        r.run_id,
        r.jump_off_month,
        r.anchor_month,
        r.forecast_start_month,
        r.forecast_end_month,

        s.eval_scope,
        s.exclude_wac_decrease_flag,

        a.MTRL_NUM,
        a.NDC_NUM,
        a.MTRL_NME_NVGTON,

        a.CUST_PROD_CATEGORY,

        a.MANUFACTURER_ID,
        a.MANUFACTURER_NAME,

        a.THERA_CLS_CD_CLEAN,
        a.THERA_CLS_DSCR,
        a.THERAPEUTIC_CLASS,

        a.PRODUCT_FAMILY,
        a.SELL_DSCR,
        a.usa_patent_expiry,

        a.historical_wac_decrease_flag,
        a.WAC_Decrease_Src,

        a.MONTH_START_DT,

        a.rolling_12m_wac,
        a.rolling_12m_buy_profit,
        a.rolling_12m_ffs,
        a.rolling_12m_vcd,
        a.rolling_12m_rdc,
        a.rolling_12m_other_buyside,

        a.observed_months_in_rolling_12m,
        a.full_12m_history_flag,
        a.has_material_12m_history_flag,
        a.material_history_bucket,

        COALESCE(
            n.has_negative_buy_profit_history_flag,
            0
        ) AS has_negative_buy_profit_history_flag

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_RUNS_v7 r

    CROSS JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_SCOPES_v7 s

    INNER JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_ROLLING12_ACTUALS_v7 a
        ON a.MONTH_START_DT = r.anchor_month

    LEFT JOIN uspd_analytics_den.analytics_gold.BUYSIDE_NEGATIVE_BUYPROFIT_HISTORY_v7 n
        ON a.MTRL_NUM = n.MTRL_NUM
       AND a.NDC_NUM  = n.NDC_NUM

    WHERE
        CASE
            WHEN s.exclude_wac_decrease_flag = 1
             AND a.historical_wac_decrease_flag = 1
                THEN 0
            ELSE 1
        END = 1

        -- AND a.has_material_12m_history_flag = 1
        -- AND a.rolling_12m_wac > 0

        AND a.valid_material_signal_flag = 1

        /* Exclude problematic historical signal from fallback construction */
        AND COALESCE(n.has_negative_buy_profit_history_flag, 0) = 0
),

grouped AS (

    /* ---------------------------------------------------------------
       PRODUCT FAMILY FALLBACK
       --------------------------------------------------------------- */
    SELECT
        run_id,
        eval_scope,

        'PRODUCT_FAMILY' AS fallback_level,
        PRODUCT_FAMILY AS fallback_key,
        MAX(PRODUCT_FAMILY) AS fallback_name,

        COUNT(DISTINCT MTRL_NUM) AS fallback_material_cnt,
        COUNT(DISTINCT CONCAT(MTRL_NUM, '||', COALESCE(NDC_NUM, ''))) AS fallback_material_ndc_cnt,

        SUM(observed_months_in_rolling_12m) AS fallback_observed_material_month_cnt,

        SUM(rolling_12m_wac) AS fallback_rolling_12m_wac,
        SUM(rolling_12m_buy_profit) AS fallback_rolling_12m_buy_profit,
        SUM(rolling_12m_ffs) AS fallback_rolling_12m_ffs,
        SUM(rolling_12m_vcd) AS fallback_rolling_12m_vcd,
        SUM(rolling_12m_rdc) AS fallback_rolling_12m_rdc,
        SUM(rolling_12m_other_buyside) AS fallback_rolling_12m_other_buyside

    FROM anchor_base

    WHERE PRODUCT_FAMILY IS NOT NULL
      AND TRIM(PRODUCT_FAMILY) <> ''
      AND UPPER(TRIM(PRODUCT_FAMILY)) <> 'UNKNOWN'

    GROUP BY
        run_id,
        eval_scope,
        PRODUCT_FAMILY

    UNION ALL

    /* ---------------------------------------------------------------
       MANUFACTURER FALLBACK
       --------------------------------------------------------------- */
    SELECT
        run_id,
        eval_scope,

        'MANUFACTURER' AS fallback_level,
        CAST(MANUFACTURER_ID AS STRING) AS fallback_key,
        MAX(MANUFACTURER_NAME) AS fallback_name,

        COUNT(DISTINCT MTRL_NUM) AS fallback_material_cnt,
        COUNT(DISTINCT CONCAT(MTRL_NUM, '||', COALESCE(NDC_NUM, ''))) AS fallback_material_ndc_cnt,

        SUM(observed_months_in_rolling_12m) AS fallback_observed_material_month_cnt,

        SUM(rolling_12m_wac) AS fallback_rolling_12m_wac,
        SUM(rolling_12m_buy_profit) AS fallback_rolling_12m_buy_profit,
        SUM(rolling_12m_ffs) AS fallback_rolling_12m_ffs,
        SUM(rolling_12m_vcd) AS fallback_rolling_12m_vcd,
        SUM(rolling_12m_rdc) AS fallback_rolling_12m_rdc,
        SUM(rolling_12m_other_buyside) AS fallback_rolling_12m_other_buyside

    FROM anchor_base

    WHERE MANUFACTURER_ID IS NOT NULL
      AND TRIM(CAST(MANUFACTURER_ID AS STRING)) <> ''

    GROUP BY
        run_id,
        eval_scope,
        CAST(MANUFACTURER_ID AS STRING)
)

SELECT
    run_id,
    eval_scope,

    fallback_level,
    fallback_key,
    fallback_name,

    fallback_material_cnt,
    fallback_material_ndc_cnt,
    fallback_observed_material_month_cnt,

    fallback_rolling_12m_wac,
    fallback_rolling_12m_buy_profit,
    fallback_rolling_12m_ffs,
    fallback_rolling_12m_vcd,
    fallback_rolling_12m_rdc,
    fallback_rolling_12m_other_buyside,

    /*
       Diagnostic only:
       This is the average monthly WAC assuming the full 12-month window.
       Useful for checking total group materiality, but not used for
       individual material forecast WAC.
    */
    fallback_rolling_12m_wac / 12 AS fallback_avg_monthly_wac_12m_full_window,

    /*
       Diagnostic only:
       Average WAC per observed material-month.
       Useful to understand sparse-history impact.
    */
    CASE
        WHEN fallback_observed_material_month_cnt > 0
        THEN fallback_rolling_12m_wac / fallback_observed_material_month_cnt
    END AS fallback_avg_wac_per_observed_material_month,

    /*
       Forecast rates:
       These are WAC-weighted group rates.
    */
    CASE
        WHEN fallback_rolling_12m_wac > 0
        THEN fallback_rolling_12m_buy_profit / fallback_rolling_12m_wac
    END AS fallback_buy_profit_rate_12m,

    CASE
        WHEN fallback_rolling_12m_wac > 0
        THEN fallback_rolling_12m_ffs / fallback_rolling_12m_wac
    END AS fallback_ffs_rate_12m,

    CASE
        WHEN fallback_rolling_12m_wac > 0
        THEN fallback_rolling_12m_vcd / fallback_rolling_12m_wac
    END AS fallback_vcd_rate_12m,

    CASE
        WHEN fallback_rolling_12m_wac > 0
        THEN fallback_rolling_12m_rdc / fallback_rolling_12m_wac
    END AS fallback_rdc_rate_12m,

    CASE
        WHEN fallback_rolling_12m_wac > 0
        THEN fallback_rolling_12m_other_buyside / fallback_rolling_12m_wac
    END AS fallback_other_buyside_rate_12m

FROM grouped

WHERE fallback_rolling_12m_wac > 0;


-- select * from 
-- uspd_analytics_den.analytics_gold.BUYSIDE_BT_LAST_VALID_MATERIAL_v7
-- where MTRL_NUM = '000000000003418068';


/* ---------------------------------------------------------------------
   STEP 6AA: LAST VALID MATERIAL-LEVEL SIGNAL FOR CARRY-FORWARD
   ---------------------------------------------------------------------

   Purpose:
     Find the most recent valid material-level rolling rate signal for each
     material/NDC, looking back across all months <= the anchor month.
     This is the source for the MATERIAL_CARRY_FORWARD parameter level in Step 6B.

   Why carry-forward is needed:
     Some materials have a valid rate history (e.g., 12 months back from 6 months
     ago) but were temporarily inactive near the anchor month. The carry-forward
     lets the model use the last known good rate rather than dropping to a product
     family fallback, which would be less accurate for these materials.

   Signal age classification (carry_forward_signal_quality):
     ANCHOR_SIGNAL        — Last valid signal is the anchor month itself (0 months ago)
     RECENT_CARRY_FORWARD — 1–3 months stale
     MODERATE_CARRY_FORWARD — 4–12 months stale
     STALE_CARRY_FORWARD  — > 12 months stale (flagged, may be unreliable)

   Note: The same eval-scope WAC decrease exclusion and negative-buy-profit
   exclusion applied in Step 6A also apply here, ensuring carry-forward
   rates come from the same clean pool.
--------------------------------------------------------------------- */

CREATE OR REPLACE TABLE
uspd_analytics_den.analytics_gold.BUYSIDE_BT_LAST_VALID_MATERIAL_v7 AS

WITH run_scope AS (

    SELECT
        r.run_id,
        r.jump_off_month,
        r.anchor_month,
        r.forecast_start_month,
        r.forecast_end_month,

        e.eval_scope,
        e.exclude_wac_decrease_flag

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_RUNS_v7 r

    CROSS JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_SCOPES_v7 e

),

material_history AS (

    SELECT

        rs.run_id,
        rs.eval_scope,

        rs.jump_off_month,
        rs.anchor_month,
        rs.forecast_start_month,
        rs.forecast_end_month,

        a.MTRL_NUM,
        a.NDC_NUM,

        a.MTRL_NME_NVGTON,
        a.CUST_PROD_CATEGORY,

        a.MANUFACTURER_ID,
        a.MANUFACTURER_NAME,

        a.THERA_CLS_CD_CLEAN,
        a.THERA_CLS_DSCR,
        a.THERAPEUTIC_CLASS,

        a.PRODUCT_FAMILY,
        a.SELL_DSCR,
        a.usa_patent_expiry,

        a.historical_wac_decrease_flag,
        a.WAC_Decrease_Src,

        a.MONTH_START_DT AS last_valid_material_month,

        MONTHS_BETWEEN(rs.anchor_month, a.MONTH_START_DT)
            AS months_since_last_valid_material_signal,

        a.rolling_12m_wac,
        a.rolling_12m_buy_profit,
        a.rolling_12m_ffs,
        a.rolling_12m_vcd,
        a.rolling_12m_rdc,
        a.rolling_12m_other_buyside,

        a.avg_monthly_wac_12m,

        a.buy_profit_rate_12m,
        a.ffs_rate_12m,
        a.vcd_rate_12m,
        a.rdc_rate_12m,
        a.other_buyside_rate_12m,

        a.observed_months_in_rolling_12m,
        a.full_12m_history_flag,
        a.has_material_12m_history_flag,
        a.material_history_bucket,

        COALESCE(
            n.has_negative_buy_profit_history_flag,
            0
        ) AS has_negative_buy_profit_history_flag,

        ROW_NUMBER() OVER (

            PARTITION BY
                rs.run_id,
                rs.eval_scope,
                a.MTRL_NUM,
                a.NDC_NUM

            ORDER BY
                a.MONTH_START_DT DESC

        ) AS rn

    FROM run_scope rs

    INNER JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_ROLLING12_ACTUALS_v7 a
        ON a.MONTH_START_DT <= rs.anchor_month

    LEFT JOIN uspd_analytics_den.analytics_gold.BUYSIDE_NEGATIVE_BUYPROFIT_HISTORY_v7 n
        ON a.MTRL_NUM = n.MTRL_NUM
       AND a.NDC_NUM  = n.NDC_NUM

    WHERE
        a.rolling_12m_wac > 0

        AND CASE
            WHEN rs.exclude_wac_decrease_flag = 1
             AND a.historical_wac_decrease_flag = 1
                THEN 0
            ELSE 1
        END = 1

        AND COALESCE(n.has_negative_buy_profit_history_flag, 0) = 0

        AND valid_material_signal_flag = 1
)

SELECT
    run_id,
    eval_scope,

    jump_off_month,
    anchor_month,
    forecast_start_month,
    forecast_end_month,

    MTRL_NUM,
    NDC_NUM,

    MTRL_NME_NVGTON,
    CUST_PROD_CATEGORY,

    MANUFACTURER_ID,
    MANUFACTURER_NAME,

    THERA_CLS_CD_CLEAN,
    THERA_CLS_DSCR,
    THERAPEUTIC_CLASS,

    PRODUCT_FAMILY,
    SELL_DSCR,
    usa_patent_expiry,

    historical_wac_decrease_flag,
    WAC_Decrease_Src,

    last_valid_material_month,
    months_since_last_valid_material_signal,

    CASE
        WHEN months_since_last_valid_material_signal = 0
            THEN 'ANCHOR_SIGNAL'
        WHEN months_since_last_valid_material_signal BETWEEN 1 AND 3
            THEN 'RECENT_CARRY_FORWARD'
        WHEN months_since_last_valid_material_signal BETWEEN 4 AND 12
            THEN 'MODERATE_CARRY_FORWARD'
        WHEN months_since_last_valid_material_signal > 12
            THEN 'STALE_CARRY_FORWARD'
        ELSE 'UNKNOWN'
    END AS carry_forward_signal_quality,

    CASE
        WHEN months_since_last_valid_material_signal > 12
            THEN 1
        ELSE 0
    END AS stale_carry_forward_flag,

    rolling_12m_wac,
    rolling_12m_buy_profit,
    rolling_12m_ffs,
    rolling_12m_vcd,
    rolling_12m_rdc,
    rolling_12m_other_buyside,

    avg_monthly_wac_12m,

    buy_profit_rate_12m,
    ffs_rate_12m,
    vcd_rate_12m,
    rdc_rate_12m,
    other_buyside_rate_12m,

    observed_months_in_rolling_12m,
    full_12m_history_flag,
    has_material_12m_history_flag,
    material_history_bucket,

    has_negative_buy_profit_history_flag

FROM material_history

WHERE rn = 1;




/* ---------------------------------------------------------------------
   STEP 6AB: FORECAST UNIVERSE AT ANCHOR MONTH
   ---------------------------------------------------------------------

   Purpose:
     Define the complete set of materials that receive a forecast for each
     backtest run. This table freezes the material universe as of the anchor
     month — every material with any rolling 12M history at that point is
     included, regardless of WAC decrease or negative buy-profit flags.

   Important design principle:
     Forecast generation and UAT scoring are intentionally separate.
       - Forecast universe: every anchor-month material gets a forecast row.
       - UAT scoring: the include_in_final_uat_flag (set later in Step 10C)
         controls which rows are included in accuracy measurement.

     This means WAC decrease materials and negative-buy-profit materials
     ARE included in the forecast (so they still get a rate prediction),
     but are excluded from UAT accuracy scoring.

   Key flags added here:
     forecast_segment        — DIRECT_MATERIAL (valid signal) vs FALLBACK_REQUIRED
     anchor_signal_status    — HAS_VALID_ANCHOR_MATERIAL_SIGNAL vs not
     anchor_history_bucket   — Bucketed count of observed months (0, 1, 2–3, 4–5, 6–11, 12+)
     needs_fallback_flag     — 1 if material will require a group fallback rate
     uat_exclusion_flag      — Explains why a material is excluded from UAT scoring
     include_in_uat_*_flag   — Scope-specific UAT eligibility flags

   The primary UAT flag used by Step 10C is:
     include_in_current_eval_scope_uat_flag
--------------------------------------------------------------------- */

CREATE OR REPLACE TABLE
uspd_analytics_den.analytics_gold.BUYSIDE_BT_FORECAST_UNIVERSE_v7 AS

WITH anchor_universe AS (

    SELECT
        r.run_id,
        e.eval_scope,

        r.jump_off_month,
        r.anchor_month,
        r.forecast_start_month,
        r.forecast_end_month,

        e.exclude_wac_decrease_flag,

        a.*,

        COALESCE(
            n.has_negative_buy_profit_history_flag,
            0
        ) AS has_negative_buy_profit_history_flag

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_RUNS_v7 r

    CROSS JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_SCOPES_v7 e

    INNER JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_ROLLING12_ACTUALS_v7 a
        ON a.MONTH_START_DT = r.anchor_month

    LEFT JOIN uspd_analytics_den.analytics_gold.BUYSIDE_NEGATIVE_BUYPROFIT_HISTORY_v7 n
        ON a.MTRL_NUM = n.MTRL_NUM
       AND a.NDC_NUM  = n.NDC_NUM

)

SELECT
    run_id,
    eval_scope,

    jump_off_month,
    anchor_month,
    forecast_start_month,
    forecast_end_month,

    exclude_wac_decrease_flag,

    MTRL_NUM,
    NDC_NUM,
    MTRL_NME_NVGTON,

    CUST_PROD_CATEGORY,

    MANUFACTURER_ID,
    MANUFACTURER_NAME,

    THERA_CLS_CD_CLEAN,
    THERA_CLS_DSCR,
    THERAPEUTIC_CLASS,

    PRODUCT_FAMILY,
    SELL_DSCR,
    usa_patent_expiry,

    historical_wac_decrease_flag,
    WAC_Decrease_Src,

    has_negative_buy_profit_history_flag,

    MONTH_START_DT,

    WAC,
    BUY_PROFIT,
    FFS,
    VCD,
    RDC,
    NRGP,
    OTHER_BUYSIDE,
    OTHER_BUY_PROFIT_AFTER_NRGP,

    observed_month_flag,

    rolling_12m_wac,
    rolling_12m_buy_profit,
    rolling_12m_ffs,
    rolling_12m_vcd,
    rolling_12m_rdc,
    rolling_12m_nrgp,
    rolling_12m_other_buyside,

    observed_months_in_rolling_12m,

    avg_monthly_wac_12m,
    avg_monthly_wac_12m_full_window,

    buy_profit_rate_12m,
    ffs_rate_12m,
    vcd_rate_12m,
    rdc_rate_12m,
    other_buyside_rate_12m,

    full_12m_history_flag,
    has_material_12m_history_flag,
    material_history_bucket,

    valid_material_signal_flag,
    negligible_rolling_12m_wac_flag,
    negative_rolling_12m_wac_flag,
    invalid_buy_profit_rate_flag,
    material_signal_quality_reason,

    /* -------------------------------------------------------------
       Forecast universe diagnostics
       ------------------------------------------------------------- */

    CASE
        -- WHEN has_material_12m_history_flag = 1
        WHEN valid_material_signal_flag = 1
            THEN 'DIRECT_MATERIAL'
        ELSE 'FALLBACK_REQUIRED'
    END AS forecast_segment,

    CASE
        -- WHEN has_material_12m_history_flag = 1
        WHEN valid_material_signal_flag = 1
            THEN 'HAS_VALID_ANCHOR_MATERIAL_SIGNAL'
        ELSE 'NO_VALID_ANCHOR_MATERIAL_SIGNAL'
    END AS anchor_signal_status,

    CASE
        WHEN observed_months_in_rolling_12m = 0
            THEN '0_MONTHS'
        WHEN observed_months_in_rolling_12m = 1
            THEN '1_MONTH'
        WHEN observed_months_in_rolling_12m BETWEEN 2 AND 3
            THEN '2_3_MONTHS'
        WHEN observed_months_in_rolling_12m BETWEEN 4 AND 5
            THEN '4_5_MONTHS'
        WHEN observed_months_in_rolling_12m BETWEEN 6 AND 11
            THEN '6_11_MONTHS'
        WHEN observed_months_in_rolling_12m >= 12
            THEN '12_PLUS_MONTHS'
        ELSE 'UNKNOWN'
    END AS anchor_history_bucket,

    CASE
        -- WHEN has_material_12m_history_flag = 1
        WHEN valid_material_signal_flag = 1
            THEN 0
        ELSE 1
    END AS needs_fallback_flag,

    CASE
        WHEN PRODUCT_FAMILY IS NOT NULL
         AND TRIM(PRODUCT_FAMILY) <> ''
         AND UPPER(TRIM(PRODUCT_FAMILY)) <> 'UNKNOWN'
            THEN 1
        ELSE 0
    END AS has_product_family_fallback_key_flag,

    CASE
        WHEN MANUFACTURER_ID IS NOT NULL
         AND TRIM(CAST(MANUFACTURER_ID AS STRING)) <> ''
            THEN 1
        ELSE 0
    END AS has_manufacturer_fallback_key_flag,

    /* -------------------------------------------------------------
       UAT eligibility flags
       -------------------------------------------------------------

       Important:
         These flags do NOT control whether a forecast is created.
         They only control whether a row should be included in scoring.

       ALL_VALID_ROWS:
         Include all materials except negative buy-profit-history materials
         if we choose to keep that exclusion for UAT.

       EXCL_WAC_DECREASE:
         Exclude WAC decrease materials from UAT scoring.
    ------------------------------------------------------------- */

    CASE
        WHEN has_negative_buy_profit_history_flag = 1
            THEN 0
        ELSE 1
    END AS include_in_uat_all_valid_rows_flag,

    CASE
        WHEN historical_wac_decrease_flag = 1
            THEN 0
        WHEN has_negative_buy_profit_history_flag = 1
            THEN 0
        ELSE 1
    END AS include_in_uat_excl_wac_decrease_flag,

    1 AS include_in_uat_all_rows_flag,

    CASE
        WHEN eval_scope = 'ALL_ROWS'
            THEN 1

        WHEN eval_scope = 'ALL_VALID_ROWS'
        AND has_negative_buy_profit_history_flag = 0
            THEN 1

        WHEN eval_scope = 'EXCL_WAC_DECREASE'
        AND historical_wac_decrease_flag = 0
        AND has_negative_buy_profit_history_flag = 0
            THEN 1
        ELSE 0
    END AS include_in_current_eval_scope_uat_flag,

    CASE
        WHEN historical_wac_decrease_flag = 1
         AND has_negative_buy_profit_history_flag = 1
            THEN 'EXCL_WAC_DECREASE_AND_NEGATIVE_BUY_PROFIT_HISTORY'

        WHEN historical_wac_decrease_flag = 1
            THEN 'EXCL_WAC_DECREASE'

        WHEN has_negative_buy_profit_history_flag = 1
            THEN 'EXCL_NEGATIVE_BUY_PROFIT_HISTORY'

        ELSE 'INCLUDED_IN_UAT'
    END AS uat_exclusion_flag

FROM anchor_universe;


/* ---------------------------------------------------------------------
   STEP 6B: FINAL FORECAST PARAMETERS
   ---------------------------------------------------------------------

   Purpose:
     Assign one set of forecast rate parameters per run_id + eval_scope +
     material/NDC. This is the central decision table of the model —
     every downstream forecast dollar is derived from the effective rates
     selected here.

   Forecast parameter source hierarchy (applied in order):
     1) MATERIAL              — Use the anchor-month rolling 12M rate directly.
                                Requires valid_material_signal_flag = 1.
     2) MATERIAL_CARRY_FORWARD — Use the most recent prior valid material rate
                                from Step 6AA. Applies when anchor signal is
                                unavailable but historical rate exists.
     3) PRODUCT_FAMILY        — WAC-weighted product family group rate from Step 6A.
                                Used when no material-level signal of any age exists.
     4) MANUFACTURER          — WAC-weighted manufacturer group rate from Step 6A.
                                Used when product family fallback is also unavailable.
     5) ZERO_DEFAULT          — All rates set to 0. Ensures every material receives
                                a forecast row rather than being dropped silently.

   Effective rate outputs (non-null by design, COALESCE'd from the selected source):
     effective_buy_profit_rate_12m
     effective_ffs_rate_12m
     effective_vcd_rate_12m
     effective_rdc_rate_12m
     effective_other_buyside_rate_12m
     effective_avg_monthly_wac_12m    — Used as the monthly WAC for dollarization

   WAC dollarization priority:
     1) Anchor avg monthly WAC (avg of observed months in rolling 12M)
     2) Carry-forward avg monthly WAC (from last valid material signal)
     3) Anchor month WAC (single month value)
     4) 0 (only when no WAC history exists at all)

   UAT assessment flag:
     include_in_uat_assessment_flag is set here based on eval_scope + uat_exclusion_flag.
     ALL_VALID_ROWS: includes INCLUDED_IN_UAT and EXCL_WAC_DECREASE materials.
     EXCL_WAC_DECREASE: includes only INCLUDED_IN_UAT materials.
--------------------------------------------------------------------- */

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_BT_PARAMS_v7 AS

WITH pf_fb AS (

    SELECT
        run_id,
        eval_scope,
        fallback_key,
        fallback_name,
        fallback_material_cnt,

        fallback_rolling_12m_wac,
        fallback_rolling_12m_buy_profit,
        fallback_rolling_12m_ffs,
        fallback_rolling_12m_vcd,
        fallback_rolling_12m_rdc,
        fallback_rolling_12m_other_buyside,

        fallback_buy_profit_rate_12m,
        fallback_ffs_rate_12m,
        fallback_vcd_rate_12m,
        fallback_rdc_rate_12m,
        fallback_other_buyside_rate_12m

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_FALLBACK_GROUP_PARAMS_v7
    WHERE fallback_level = 'PRODUCT_FAMILY'

),

mfr_fb AS (

    SELECT
        run_id,
        eval_scope,
        fallback_key,
        fallback_name,
        fallback_material_cnt,

        fallback_rolling_12m_wac,
        fallback_rolling_12m_buy_profit,
        fallback_rolling_12m_ffs,
        fallback_rolling_12m_vcd,
        fallback_rolling_12m_rdc,
        fallback_rolling_12m_other_buyside,

        fallback_buy_profit_rate_12m,
        fallback_ffs_rate_12m,
        fallback_vcd_rate_12m,
        fallback_rdc_rate_12m,
        fallback_other_buyside_rate_12m

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_FALLBACK_GROUP_PARAMS_v7
    WHERE fallback_level = 'MANUFACTURER'

),

joined AS (

    SELECT
        a.*,

        /* -------------------------------------------------------------
           Last valid material signal from Step 6AA
        ------------------------------------------------------------- */
        lvm.last_valid_material_month,
        lvm.months_since_last_valid_material_signal,

        CASE
            WHEN lvm.last_valid_material_month IS NULL
                THEN 'NO_CARRY_FORWARD_SIGNAL'
            WHEN lvm.months_since_last_valid_material_signal = 0
                THEN 'ANCHOR_SIGNAL'
            WHEN lvm.months_since_last_valid_material_signal BETWEEN 1 AND 3
                THEN 'RECENT_CARRY_FORWARD'
            WHEN lvm.months_since_last_valid_material_signal BETWEEN 4 AND 12
                THEN 'MODERATE_CARRY_FORWARD'
            WHEN lvm.months_since_last_valid_material_signal > 12
                THEN 'STALE_CARRY_FORWARD'
            ELSE 'UNKNOWN'
        END AS carry_forward_signal_quality,

        CASE
            WHEN lvm.months_since_last_valid_material_signal > 12
                THEN 1
            ELSE 0
        END AS stale_carry_forward_flag,

        lvm.rolling_12m_wac AS lvm_rolling_12m_wac,
        lvm.rolling_12m_buy_profit AS lvm_rolling_12m_buy_profit,
        lvm.rolling_12m_ffs AS lvm_rolling_12m_ffs,
        lvm.rolling_12m_vcd AS lvm_rolling_12m_vcd,
        lvm.rolling_12m_rdc AS lvm_rolling_12m_rdc,
        lvm.rolling_12m_other_buyside AS lvm_rolling_12m_other_buyside,

        lvm.avg_monthly_wac_12m AS lvm_avg_monthly_wac_12m,

        lvm.buy_profit_rate_12m AS lvm_buy_profit_rate_12m,
        lvm.ffs_rate_12m AS lvm_ffs_rate_12m,
        lvm.vcd_rate_12m AS lvm_vcd_rate_12m,
        lvm.rdc_rate_12m AS lvm_rdc_rate_12m,
        lvm.other_buyside_rate_12m AS lvm_other_buyside_rate_12m,

        lvm.observed_months_in_rolling_12m AS lvm_observed_months_in_rolling_12m,
        lvm.full_12m_history_flag AS lvm_full_12m_history_flag,
        lvm.has_material_12m_history_flag AS lvm_has_material_12m_history_flag,
        lvm.material_history_bucket AS lvm_material_history_bucket,

        /* -------------------------------------------------------------
           Product Family fallback
        ------------------------------------------------------------- */
        pf_fb.fallback_key AS pf_fallback_key,
        pf_fb.fallback_name AS pf_fallback_name,
        pf_fb.fallback_material_cnt AS pf_fallback_material_cnt,

        pf_fb.fallback_rolling_12m_wac AS pf_fallback_rolling_12m_wac,
        pf_fb.fallback_rolling_12m_buy_profit AS pf_fallback_rolling_12m_buy_profit,
        pf_fb.fallback_rolling_12m_ffs AS pf_fallback_rolling_12m_ffs,
        pf_fb.fallback_rolling_12m_vcd AS pf_fallback_rolling_12m_vcd,
        pf_fb.fallback_rolling_12m_rdc AS pf_fallback_rolling_12m_rdc,
        pf_fb.fallback_rolling_12m_other_buyside AS pf_fallback_rolling_12m_other_buyside,

        pf_fb.fallback_buy_profit_rate_12m AS pf_fallback_buy_profit_rate_12m,
        pf_fb.fallback_ffs_rate_12m AS pf_fallback_ffs_rate_12m,
        pf_fb.fallback_vcd_rate_12m AS pf_fallback_vcd_rate_12m,
        pf_fb.fallback_rdc_rate_12m AS pf_fallback_rdc_rate_12m,
        pf_fb.fallback_other_buyside_rate_12m AS pf_fallback_other_buyside_rate_12m,

        /* -------------------------------------------------------------
           Manufacturer fallback
        ------------------------------------------------------------- */
        mfr_fb.fallback_key AS mfr_fallback_key,
        mfr_fb.fallback_name AS mfr_fallback_name,
        mfr_fb.fallback_material_cnt AS mfr_fallback_material_cnt,

        mfr_fb.fallback_rolling_12m_wac AS mfr_fallback_rolling_12m_wac,
        mfr_fb.fallback_rolling_12m_buy_profit AS mfr_fallback_rolling_12m_buy_profit,
        mfr_fb.fallback_rolling_12m_ffs AS mfr_fallback_rolling_12m_ffs,
        mfr_fb.fallback_rolling_12m_vcd AS mfr_fallback_rolling_12m_vcd,
        mfr_fb.fallback_rolling_12m_rdc AS mfr_fallback_rolling_12m_rdc,
        mfr_fb.fallback_rolling_12m_other_buyside AS mfr_fallback_rolling_12m_other_buyside,

        mfr_fb.fallback_buy_profit_rate_12m AS mfr_fallback_buy_profit_rate_12m,
        mfr_fb.fallback_ffs_rate_12m AS mfr_fallback_ffs_rate_12m,
        mfr_fb.fallback_vcd_rate_12m AS mfr_fallback_vcd_rate_12m,
        mfr_fb.fallback_rdc_rate_12m AS mfr_fallback_rdc_rate_12m,
        mfr_fb.fallback_other_buyside_rate_12m AS mfr_fallback_other_buyside_rate_12m

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_FORECAST_UNIVERSE_v7 a

    LEFT JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_LAST_VALID_MATERIAL_v7 lvm
        ON a.run_id     = lvm.run_id
       AND a.eval_scope = lvm.eval_scope
       AND a.MTRL_NUM   = lvm.MTRL_NUM
       AND a.NDC_NUM    = lvm.NDC_NUM

    LEFT JOIN pf_fb
        ON a.run_id       = pf_fb.run_id
       AND a.eval_scope   = pf_fb.eval_scope
       AND a.PRODUCT_FAMILY = pf_fb.fallback_key

    LEFT JOIN mfr_fb
        ON a.run_id     = mfr_fb.run_id
       AND a.eval_scope = mfr_fb.eval_scope
       AND CAST(a.MANUFACTURER_ID AS STRING) = mfr_fb.fallback_key

),

decisioned AS (

    SELECT
        j.*,

        /* -------------------------------------------------------------
           Source availability flags
        ------------------------------------------------------------- */
        CASE
            -- WHEN j.has_material_12m_history_flag = 1
            WHEN j.valid_material_signal_flag = 1
                THEN 1
            ELSE 0
        END AS material_source_eligible_flag,

        CASE
            WHEN j.last_valid_material_month IS NOT NULL
                THEN 1
            ELSE 0
        END AS material_carry_forward_eligible_flag,

        CASE
            WHEN j.pf_fallback_key IS NOT NULL
                THEN 1
            ELSE 0
        END AS product_family_eligible_flag,

        CASE
            WHEN j.mfr_fallback_key IS NOT NULL
                THEN 1
            ELSE 0
        END AS manufacturer_eligible_flag,

        /* -------------------------------------------------------------
           Final forecast parameter source
        ------------------------------------------------------------- */
        CASE
            -- WHEN j.has_material_12m_history_flag = 1
            --     THEN 'MATERIAL'

            WHEN valid_material_signal_flag = 1
                THEN 'MATERIAL'

            WHEN j.last_valid_material_month IS NOT NULL
                THEN 'MATERIAL_CARRY_FORWARD'

            WHEN j.pf_fallback_key IS NOT NULL
                THEN 'PRODUCT_FAMILY'

            WHEN j.mfr_fallback_key IS NOT NULL
                THEN 'MANUFACTURER'

            ELSE 'ZERO_DEFAULT'
        END AS forecast_parameter_source,

        CASE
            -- WHEN j.has_material_12m_history_flag = 1
            WHEN j.valid_material_signal_flag = 1
                THEN 1

            WHEN j.last_valid_material_month IS NOT NULL
                THEN 2

            WHEN j.pf_fallback_key IS NOT NULL
                THEN 3

            WHEN j.mfr_fallback_key IS NOT NULL
                THEN 4

            ELSE 99
        END AS forecast_parameter_source_rank,

        CASE
            -- WHEN j.has_material_12m_history_flag = 1
            WHEN j.valid_material_signal_flag = 1
                THEN 'DIRECT_VALID_MATERIAL_SIGNAL'

            WHEN j.last_valid_material_month IS NOT NULL
                THEN 'LAST_VALID_MATERIAL_SIGNAL_CARRIED_FORWARD'

            WHEN j.pf_fallback_key IS NOT NULL
                THEN 'PRODUCT_FAMILY_FALLBACK'

            WHEN j.mfr_fallback_key IS NOT NULL
                THEN 'MANUFACTURER_FALLBACK'

            ELSE 'NO_SIGNAL_AVAILABLE_ZERO_RATE_DEFAULT'
        END AS parameter_selection_reason

    FROM joined j

)

SELECT
    d.*,

    /* -------------------------------------------------------------
       Effective Buy Profit Rate
       Non-null by design.
    ------------------------------------------------------------- */
    CASE
        WHEN forecast_parameter_source = 'MATERIAL'
            THEN COALESCE(buy_profit_rate_12m, 0)

        WHEN forecast_parameter_source = 'MATERIAL_CARRY_FORWARD'
            THEN COALESCE(lvm_buy_profit_rate_12m, 0)

        WHEN forecast_parameter_source = 'PRODUCT_FAMILY'
            THEN COALESCE(pf_fallback_buy_profit_rate_12m, 0)

        WHEN forecast_parameter_source = 'MANUFACTURER'
            THEN COALESCE(mfr_fallback_buy_profit_rate_12m, 0)

        ELSE 0
    END AS effective_buy_profit_rate_12m,

    /* -------------------------------------------------------------
       Effective FFS Rate
       Non-null by design.
    ------------------------------------------------------------- */
    CASE
        WHEN forecast_parameter_source = 'MATERIAL'
            THEN COALESCE(ffs_rate_12m, 0)

        WHEN forecast_parameter_source = 'MATERIAL_CARRY_FORWARD'
            THEN COALESCE(lvm_ffs_rate_12m, 0)

        WHEN forecast_parameter_source = 'PRODUCT_FAMILY'
            THEN COALESCE(pf_fallback_ffs_rate_12m, 0)

        WHEN forecast_parameter_source = 'MANUFACTURER'
            THEN COALESCE(mfr_fallback_ffs_rate_12m, 0)

        ELSE 0
    END AS effective_ffs_rate_12m,

    /* -------------------------------------------------------------
       Effective VCD Rate
       Non-null by design.
    ------------------------------------------------------------- */
    CASE
        WHEN forecast_parameter_source = 'MATERIAL'
            THEN COALESCE(vcd_rate_12m, 0)

        WHEN forecast_parameter_source = 'MATERIAL_CARRY_FORWARD'
            THEN COALESCE(lvm_vcd_rate_12m, 0)

        WHEN forecast_parameter_source = 'PRODUCT_FAMILY'
            THEN COALESCE(pf_fallback_vcd_rate_12m, 0)

        WHEN forecast_parameter_source = 'MANUFACTURER'
            THEN COALESCE(mfr_fallback_vcd_rate_12m, 0)

        ELSE 0
    END AS effective_vcd_rate_12m,

    /* -------------------------------------------------------------
       Effective RDC Rate
       Non-null by design.
    ------------------------------------------------------------- */
    CASE
        WHEN forecast_parameter_source = 'MATERIAL'
            THEN COALESCE(rdc_rate_12m, 0)

        WHEN forecast_parameter_source = 'MATERIAL_CARRY_FORWARD'
            THEN COALESCE(lvm_rdc_rate_12m, 0)

        WHEN forecast_parameter_source = 'PRODUCT_FAMILY'
            THEN COALESCE(pf_fallback_rdc_rate_12m, 0)

        WHEN forecast_parameter_source = 'MANUFACTURER'
            THEN COALESCE(mfr_fallback_rdc_rate_12m, 0)

        ELSE 0
    END AS effective_rdc_rate_12m,

    /* -------------------------------------------------------------
       Effective Other Buyside Rate
       Non-null by design.
    ------------------------------------------------------------- */
    CASE
        WHEN forecast_parameter_source = 'MATERIAL'
            THEN COALESCE(other_buyside_rate_12m, 0)

        WHEN forecast_parameter_source = 'MATERIAL_CARRY_FORWARD'
            THEN COALESCE(lvm_other_buyside_rate_12m, 0)

        WHEN forecast_parameter_source = 'PRODUCT_FAMILY'
            THEN COALESCE(pf_fallback_other_buyside_rate_12m, 0)

        WHEN forecast_parameter_source = 'MANUFACTURER'
            THEN COALESCE(mfr_fallback_other_buyside_rate_12m, 0)

        ELSE 0
    END AS effective_other_buyside_rate_12m,

    /* -------------------------------------------------------------
       Effective monthly WAC for dollarized forecast
       Non-null by design.

       Priority:
         1) Anchor material avg monthly WAC
         2) Last valid material avg monthly WAC
         3) Anchor-month WAC
         4) 0
    ------------------------------------------------------------- */
    COALESCE(
        avg_monthly_wac_12m,
        lvm_avg_monthly_wac_12m,
        WAC,
        0
    ) AS effective_avg_monthly_wac_12m,

    CASE
        WHEN COALESCE(avg_monthly_wac_12m, 0) > 0
            THEN 'ANCHOR_AVG_OBSERVED_MONTH_WAC_12M'

        WHEN COALESCE(lvm_avg_monthly_wac_12m, 0) > 0
            THEN 'CARRY_FORWARD_AVG_OBSERVED_MONTH_WAC_12M'

        WHEN COALESCE(WAC, 0) > 0
            THEN 'ANCHOR_MONTH_WAC'

        ELSE 'ZERO_WAC_NO_AVAILABLE_WAC_BASIS'
    END AS effective_wac_source,

    /* -------------------------------------------------------------
       Parameter support diagnostics
    ------------------------------------------------------------- */
    CASE
        WHEN forecast_parameter_source = 'MATERIAL'
            THEN 1

        WHEN forecast_parameter_source = 'MATERIAL_CARRY_FORWARD'
            THEN 1

        WHEN forecast_parameter_source = 'PRODUCT_FAMILY'
            THEN COALESCE(pf_fallback_material_cnt, 0)

        WHEN forecast_parameter_source = 'MANUFACTURER'
            THEN COALESCE(mfr_fallback_material_cnt, 0)

        ELSE 0
    END AS parameter_support_material_cnt,

    CASE
        WHEN forecast_parameter_source = 'MATERIAL'
            THEN COALESCE(rolling_12m_wac, 0)

        WHEN forecast_parameter_source = 'MATERIAL_CARRY_FORWARD'
            THEN COALESCE(lvm_rolling_12m_wac, 0)

        WHEN forecast_parameter_source = 'PRODUCT_FAMILY'
            THEN COALESCE(pf_fallback_rolling_12m_wac, 0)

        WHEN forecast_parameter_source = 'MANUFACTURER'
            THEN COALESCE(mfr_fallback_rolling_12m_wac, 0)

        ELSE 0
    END AS parameter_support_rolling_12m_wac,

    /* -------------------------------------------------------------
       UAT assessment flag

       Forecast generation:
         all materials flow through.

       UAT scoring:
         ALL_VALID_ROWS includes:
           INCLUDED_IN_UAT
           EXCL_WAC_DECREASE

         EXCL_WAC_DECREASE includes:
           INCLUDED_IN_UAT only
    ------------------------------------------------------------- */
    CASE
        WHEN eval_scope = 'ALL_VALID_ROWS'
         AND COALESCE(uat_exclusion_flag, 'INCLUDED_IN_UAT') IN (
                'INCLUDED_IN_UAT',
                'EXCL_WAC_DECREASE'
             )
            THEN 1

        WHEN eval_scope = 'EXCL_WAC_DECREASE'
         AND COALESCE(uat_exclusion_flag, 'INCLUDED_IN_UAT') = 'INCLUDED_IN_UAT'
            THEN 1

        ELSE 0
    END AS include_in_uat_assessment_flag

FROM decisioned d;


/* ---------------------------------------------------------------------
   STEP 6D: MATERIAL-LEVEL JAN/FEB SEASONALITY
   ---------------------------------------------------------------------

   Purpose:
     Compute a month-of-year seasonal adjustment factor for January and
     February at the individual material/NDC level.

   Seasonality definition:
     material_seasonal_factor = month_buy_profit_rate / overall_buy_profit_rate

   Example:
     If a material's January average rate = 5.0% and its overall rate = 4.0%,
     then January seasonal factor = 1.25 (January tends to be above average).

   In the current pipeline, only downward Jan/Feb seasonality is applied to
   the final forecast. Upward-only or full bidirectional seasonality variants
   exist in commented-out code in Step 7.

   Eligibility guardrails (config CTE):
     min_month_obs_cnt  = 2  — Must have at least 2 distinct January (or February)
                               observations in history
     min_total_obs_cnt  = 12 — Must have at least 12 observed months overall
     min_month_wac      = 100 — January/February WAC must be >= $100
     min_total_wac      = 1000 — Total historical WAC must be >= $1,000
     min_overall_rate   = 0.0001 — Overall rate must be positive (avoids div-by-zero)
     min_seasonal_factor = 0.50 — Factor is capped at a minimum of 0.50
     max_seasonal_factor = 2.00 — Factor is capped at a maximum of 2.00

   If any guardrail is not met, material_seasonality_eligible_flag = 0 and
   material_seasonal_factor = 1.0 (no adjustment).

   Note: Only uses historical months up to and including the anchor month (no leakage).
--------------------------------------------------------------------- */

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_BT_MATERIAL_SEASONALITY_v7 AS

WITH config AS (
    SELECT
        2 AS min_month_obs_cnt,
        12 AS min_total_obs_cnt,
        100 AS min_month_wac,
        1000 AS min_total_wac,
        0.0001 AS min_overall_rate,
        0.50 AS min_seasonal_factor,
        2.00 AS max_seasonal_factor
),

run_scope AS (
    SELECT
        r.run_id,
        r.anchor_month,
        e.eval_scope
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_RUNS_v7 r
    CROSS JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_SCOPES_v7 e
),

valid_history AS (
    SELECT
        rs.run_id,
        rs.eval_scope,
        rs.anchor_month,

        a.mtrl_num,
        a.ndc_num,
        a.mtrl_nme_nvgton,
        a.product_family,
        a.manufacturer_name,

        a.month_start_dt,
        MONTH(a.month_start_dt) AS month_num,

        COALESCE(a.wac, 0) AS wac,
        COALESCE(a.buy_profit, 0) AS buy_profit

    FROM run_scope rs

    INNER JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_PANEL_v7 a
        ON a.month_start_dt <= rs.anchor_month

    WHERE COALESCE(a.observed_month_flag, 0) = 1
      AND COALESCE(a.wac, 0) >= 100
      AND COALESCE(a.buy_profit, 0) >= 0
      AND COALESCE(a.buy_profit, 0) / NULLIF(COALESCE(a.wac, 0), 0) BETWEEN 0 AND 1
),

month_rollup AS (
    SELECT
        run_id,
        eval_scope,

        mtrl_num,
        ndc_num,

        month_num,

        COUNT(DISTINCT month_start_dt) AS month_obs_cnt,
        SUM(wac) AS month_wac,
        SUM(buy_profit) AS month_buy_profit,

        CASE
            WHEN SUM(wac) > 0
            THEN SUM(buy_profit) / SUM(wac)
        END AS month_buy_profit_rate

    FROM valid_history

    GROUP BY
        run_id,
        eval_scope,
        mtrl_num,
        ndc_num,
        month_num
),

overall_rollup AS (
    SELECT
        run_id,
        eval_scope,

        mtrl_num,
        ndc_num,

        COUNT(DISTINCT month_start_dt) AS total_obs_cnt,
        SUM(wac) AS total_wac,
        SUM(buy_profit) AS total_buy_profit,

        CASE
            WHEN SUM(wac) > 0
            THEN SUM(buy_profit) / SUM(wac)
        END AS overall_buy_profit_rate

    FROM valid_history

    GROUP BY
        run_id,
        eval_scope,
        mtrl_num,
        ndc_num
),

joined AS (
    SELECT
        m.run_id,
        m.eval_scope,

        m.mtrl_num,
        m.ndc_num,
        m.month_num,

        m.month_obs_cnt,
        o.total_obs_cnt,

        m.month_wac,
        o.total_wac,

        m.month_buy_profit,
        o.total_buy_profit,

        m.month_buy_profit_rate,
        o.overall_buy_profit_rate,

        CASE
            WHEN o.overall_buy_profit_rate > 0
            THEN m.month_buy_profit_rate / o.overall_buy_profit_rate
        END AS raw_material_seasonal_factor

    FROM month_rollup m

    INNER JOIN overall_rollup o
        ON m.run_id = o.run_id
       AND m.eval_scope = o.eval_scope
       AND m.mtrl_num = o.mtrl_num
       AND m.ndc_num = o.ndc_num
)

SELECT
    j.run_id,
    j.eval_scope,

    j.mtrl_num,
    j.ndc_num,
    j.month_num,

    j.month_obs_cnt,
    j.total_obs_cnt,

    j.month_wac,
    j.total_wac,

    j.month_buy_profit,
    j.total_buy_profit,

    j.month_buy_profit_rate,
    j.overall_buy_profit_rate,

    j.raw_material_seasonal_factor,

    CASE
        WHEN j.month_obs_cnt >= c.min_month_obs_cnt
         AND j.total_obs_cnt >= c.min_total_obs_cnt
         AND j.month_wac >= c.min_month_wac
         AND j.total_wac >= c.min_total_wac
         AND j.overall_buy_profit_rate >= c.min_overall_rate
         AND j.raw_material_seasonal_factor IS NOT NULL
        THEN LEAST(
                c.max_seasonal_factor,
                GREATEST(c.min_seasonal_factor, j.raw_material_seasonal_factor)
             )
        ELSE 1.0
    END AS material_seasonal_factor,

    CASE
        WHEN j.month_obs_cnt >= c.min_month_obs_cnt
         AND j.total_obs_cnt >= c.min_total_obs_cnt
         AND j.month_wac >= c.min_month_wac
         AND j.total_wac >= c.min_total_wac
         AND j.overall_buy_profit_rate >= c.min_overall_rate
         AND j.raw_material_seasonal_factor IS NOT NULL
        THEN 1
        ELSE 0
    END AS material_seasonality_eligible_flag

FROM joined j
CROSS JOIN config c;



/* ---------------------------------------------------------------------
   STEP 6E: PRODUCT-FAMILY JAN/FEB SEASONALITY
   ---------------------------------------------------------------------

   Purpose:
     Compute Jan/Feb seasonal factors at the product family + manufacturer
     level. Applied when material-level seasonality (Step 6D) is ineligible
     or unavailable.

   Same factor definition as Step 6D:
     product_family_seasonal_factor = month_rate / overall_rate
     (for January or February, grouped at the product family + manufacturer grain)

   Eligibility guardrails (config CTE) — more lenient than material level
   because more data is pooled:
     min_month_obs_cnt  = 6   — At least 6 January (or February) observations
     min_total_obs_cnt  = 24  — At least 24 total observed months across the group
     min_month_wac      = 1000  — Jan/Feb group WAC >= $1,000
     min_total_wac      = 10000 — Total group WAC >= $10,000
     min_overall_rate   = 0.0001
     min_seasonal_factor = 0.50
     max_seasonal_factor = 2.00

   In Step 7, the seasonal factor hierarchy is:
     1) Material-level factor (if eligible)
     2) Product-family factor (if material-level is ineligible)
     3) No adjustment (factor = 1.0)
--------------------------------------------------------------------- */

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_BT_PRODUCT_FAMILY_SEASONALITY_v7 AS

WITH config AS (
    SELECT
        6 AS min_month_obs_cnt,
        24 AS min_total_obs_cnt,
        1000 AS min_month_wac,
        10000 AS min_total_wac,
        0.0001 AS min_overall_rate,
        0.50 AS min_seasonal_factor,
        2.00 AS max_seasonal_factor
),

run_scope AS (
    SELECT
        r.run_id,
        r.anchor_month,
        e.eval_scope
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_RUNS_v7 r
    CROSS JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_SCOPES_v7 e
),

valid_history AS (
    SELECT
        rs.run_id,
        rs.eval_scope,
        rs.anchor_month,

        a.product_family,
        a.manufacturer_name,

        a.month_start_dt,
        MONTH(a.month_start_dt) AS month_num,

        COALESCE(a.wac, 0) AS wac,
        COALESCE(a.buy_profit, 0) AS buy_profit

    FROM run_scope rs

    INNER JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_PANEL_v7 a
        ON a.month_start_dt <= rs.anchor_month

    WHERE COALESCE(a.observed_month_flag, 0) = 1
      AND COALESCE(a.wac, 0) >= 100
      AND COALESCE(a.buy_profit, 0) >= 0
      AND COALESCE(a.buy_profit, 0) / NULLIF(COALESCE(a.wac, 0), 0) BETWEEN 0 AND 1
      AND a.product_family IS NOT NULL
      AND TRIM(a.product_family) <> ''
      AND UPPER(TRIM(a.product_family)) <> 'UNKNOWN'
      AND a.manufacturer_name IS NOT NULL
      AND TRIM(a.manufacturer_name) <> ''
),

month_rollup AS (
    SELECT
        run_id,
        eval_scope,

        product_family,
        manufacturer_name,
        month_num,

        COUNT(DISTINCT month_start_dt) AS month_obs_cnt,
        SUM(wac) AS month_wac,
        SUM(buy_profit) AS month_buy_profit,

        CASE
            WHEN SUM(wac) > 0
            THEN SUM(buy_profit) / SUM(wac)
        END AS month_buy_profit_rate

    FROM valid_history

    GROUP BY
        run_id,
        eval_scope,
        product_family,
        manufacturer_name,
        month_num
),

overall_rollup AS (
    SELECT
        run_id,
        eval_scope,

        product_family,
        manufacturer_name,

        COUNT(DISTINCT month_start_dt) AS total_obs_cnt,
        SUM(wac) AS total_wac,
        SUM(buy_profit) AS total_buy_profit,

        CASE
            WHEN SUM(wac) > 0
            THEN SUM(buy_profit) / SUM(wac)
        END AS overall_buy_profit_rate

    FROM valid_history

    GROUP BY
        run_id,
        eval_scope,
        product_family,
        manufacturer_name
),

joined AS (
    SELECT
        m.run_id,
        m.eval_scope,

        m.product_family,
        m.manufacturer_name,
        m.month_num,

        m.month_obs_cnt,
        o.total_obs_cnt,

        m.month_wac,
        o.total_wac,

        m.month_buy_profit,
        o.total_buy_profit,

        m.month_buy_profit_rate,
        o.overall_buy_profit_rate,

        CASE
            WHEN o.overall_buy_profit_rate > 0
            THEN m.month_buy_profit_rate / o.overall_buy_profit_rate
        END AS raw_product_family_seasonal_factor

    FROM month_rollup m

    INNER JOIN overall_rollup o
        ON m.run_id = o.run_id
       AND m.eval_scope = o.eval_scope
       AND UPPER(TRIM(m.product_family)) = UPPER(TRIM(o.product_family))
       AND UPPER(TRIM(m.manufacturer_name)) = UPPER(TRIM(o.manufacturer_name))
)

SELECT
    j.run_id,
    j.eval_scope,

    j.product_family,
    j.manufacturer_name,
    j.month_num,

    j.month_obs_cnt,
    j.total_obs_cnt,

    j.month_wac,
    j.total_wac,

    j.month_buy_profit,
    j.total_buy_profit,

    j.month_buy_profit_rate,
    j.overall_buy_profit_rate,

    j.raw_product_family_seasonal_factor,

    CASE
        WHEN j.month_obs_cnt >= c.min_month_obs_cnt
         AND j.total_obs_cnt >= c.min_total_obs_cnt
         AND j.month_wac >= c.min_month_wac
         AND j.total_wac >= c.min_total_wac
         AND j.overall_buy_profit_rate >= c.min_overall_rate
         AND j.raw_product_family_seasonal_factor IS NOT NULL
        THEN LEAST(
                c.max_seasonal_factor,
                GREATEST(c.min_seasonal_factor, j.raw_product_family_seasonal_factor)
             )
        ELSE 1.0
    END AS product_family_seasonal_factor,

    CASE
        WHEN j.month_obs_cnt >= c.min_month_obs_cnt
         AND j.total_obs_cnt >= c.min_total_obs_cnt
         AND j.month_wac >= c.min_month_wac
         AND j.total_wac >= c.min_total_wac
         AND j.overall_buy_profit_rate >= c.min_overall_rate
         AND j.raw_product_family_seasonal_factor IS NOT NULL
        THEN 1
        ELSE 0
    END AS product_family_seasonality_eligible_flag

FROM joined j
CROSS JOIN config c;



/* ---------------------------------------------------------------------
   STEP 7: MONTHLY FORECAST — RATE × ACTUAL FUTURE WAC
   ---------------------------------------------------------------------

   Purpose:
     Generate one forecast row per material/NDC/month for all forecast
     months in each backtest run's horizon. The forecast dollar value
     is: forecast_rate × actual_future_month_WAC.

   Key design:
     - Uses actual future-month WAC (not forecast WAC) for dollarization.
       This isolates the rate forecasting error from any WAC volume error,
       allowing a clean evaluation of buy-rate forecast accuracy.
     - The base forecast rate from Step 6B is modified by the Jan/Feb
       seasonal factor before dollarization.

   Seasonal adjustment (Jan/Feb only in current design):
     1) If material-level seasonality is eligible → apply material factor
     2) Else if product-family seasonality is eligible → apply family factor
     3) Otherwise → no adjustment (factor = 1.0)
     The post-seasonality rate is clamped to [0.0, 1.0] before dollarization.

   Commented-out code preserves earlier design variants:
     - Override config CTE: a product-family level manual rate override
       framework that was built but is currently disabled.
     - Upward + downward seasonality: an earlier variant applied seasonal
       factors to all 12 months (vs. current Jan/Feb only design).

   Outputs per forecast row:
     forecast_buy_profit_rate         — Final buy-profit rate after seasonality
     forecast_monthly_buy_profit      — forecast_buy_profit_rate × dollarization_wac
     forecast_monthly_ffs/vcd/rdc     — Component forecasts (no seasonality applied)
     actual_monthly_*                 — Actual values joined from the panel for comparison
     seasonality_source               — Which level of seasonality was used
     seasonality_applied_flag         — 1 if seasonal factor differs from 1.0
     seasonality_rate_capped_flag     — 1 if clamping was triggered by seasonality
-----------------------------------------------------------------------*/

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_FORECAST_v7 AS

WITH future_months AS (
    SELECT
        r.run_id,
        EXPLODE(
            SEQUENCE(
                r.forecast_start_month,
                LEAST(r.forecast_end_month, TO_DATE('2026-06-01')),
                INTERVAL 1 MONTH
            )
        ) AS month_start_dt
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_RUNS_v7 r
),

actual_monthly AS (
    SELECT
        mtrl_num,
        ndc_num,
        month_start_dt,

        COALESCE(wac, 0) AS actual_monthly_wac,
        COALESCE(buy_profit, 0) AS actual_monthly_buy_profit,
        COALESCE(ffs, 0) AS actual_monthly_ffs,
        COALESCE(vcd, 0) AS actual_monthly_vcd,
        COALESCE(rdc, 0) AS actual_monthly_rdc,
        COALESCE(other_buyside, 0) AS actual_monthly_other_buyside,

        buy_profit_rate AS actual_buy_profit_rate,
        ffs_rate AS actual_ffs_rate,
        vcd_rate AS actual_vcd_rate,
        rdc_rate AS actual_rdc_rate,
        other_buyside_rate AS actual_other_buyside_rate,

        observed_month_flag AS actual_observed_month_flag

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_PANEL_v7
),

-- override_config AS (
--     SELECT
--         product_family,
--         manufacturer_name,
--         override_type,
--         override_value,
--         month_num,
--         effective_start_month,
--         effective_end_month,
--         active_flag,
--         override_reason

--     FROM uspd_analytics_den.analytics_gold.BUYSIDE_PRODUCT_FAMILY_OVERRIDE_CONFIG_v7

--     WHERE active_flag = 1
-- ),

forecast_base AS (
    SELECT
        p.run_id,
        p.eval_scope,

        p.jump_off_month,
        p.anchor_month,
        p.forecast_start_month,
        p.forecast_end_month,

        f.month_start_dt,

        p.mtrl_num,
        p.ndc_num,
        p.mtrl_nme_nvgton,

        p.cust_prod_category,

        p.manufacturer_id,
        p.manufacturer_name,

        p.thera_cls_cd_clean,
        p.thera_cls_dscr,
        p.therapeutic_class,

        p.product_family,
        p.sell_dscr,
        p.usa_patent_expiry,

        p.historical_wac_decrease_flag,
        p.wac_decrease_src,

        p.has_negative_buy_profit_history_flag,
        p.uat_exclusion_flag,
        p.include_in_uat_assessment_flag,

        p.forecast_segment,
        p.anchor_signal_status,
        p.anchor_history_bucket,
        p.needs_fallback_flag,

        p.forecast_parameter_source,
        p.forecast_parameter_source_rank,
        p.parameter_selection_reason,

        p.effective_wac_source,

        p.material_source_eligible_flag,
        p.material_carry_forward_eligible_flag,
        p.product_family_eligible_flag,
        p.manufacturer_eligible_flag,

        p.carry_forward_signal_quality,
        p.stale_carry_forward_flag,
        p.last_valid_material_month,
        p.months_since_last_valid_material_signal,

        p.parameter_support_material_cnt,
        p.parameter_support_rolling_12m_wac,

        p.observed_months_in_rolling_12m,
        p.full_12m_history_flag,
        p.has_material_12m_history_flag,
        p.material_history_bucket,

        p.lvm_observed_months_in_rolling_12m,
        p.lvm_full_12m_history_flag,
        p.lvm_has_material_12m_history_flag,
        p.lvm_material_history_bucket,

        COALESCE(p.effective_avg_monthly_wac_12m, 0) AS parameter_effective_avg_monthly_wac_12m,

        COALESCE(a.actual_monthly_wac, 0) AS actual_monthly_wac,
        COALESCE(a.actual_monthly_wac, 0) AS dollarization_wac,
        COALESCE(a.actual_observed_month_flag, 0) AS actual_observed_month_flag,

        COALESCE(a.actual_monthly_buy_profit, 0) AS actual_monthly_buy_profit,
        COALESCE(a.actual_monthly_ffs, 0) AS actual_monthly_ffs,
        COALESCE(a.actual_monthly_vcd, 0) AS actual_monthly_vcd,
        COALESCE(a.actual_monthly_rdc, 0) AS actual_monthly_rdc,
        COALESCE(a.actual_monthly_other_buyside, 0) AS actual_monthly_other_buyside,

        a.actual_buy_profit_rate,
        a.actual_ffs_rate,
        a.actual_vcd_rate,
        a.actual_rdc_rate,
        a.actual_other_buyside_rate,

        COALESCE(p.effective_buy_profit_rate_12m, 0) AS base_forecast_buy_profit_rate,
        COALESCE(p.effective_ffs_rate_12m, 0) AS forecast_ffs_rate,
        COALESCE(p.effective_vcd_rate_12m, 0) AS forecast_vcd_rate,
        COALESCE(p.effective_rdc_rate_12m, 0) AS forecast_rdc_rate,
        COALESCE(p.effective_other_buyside_rate_12m, 0) AS effective_other_buyside_rate_12m,

        -- o.override_type AS buy_profit_override_type,
        -- o.override_value AS buy_profit_override_value,
        -- o.month_num AS buy_profit_override_month_num,
        -- o.override_reason AS buy_profit_override_reason,

        -- CASE
        --     WHEN o.override_type IS NOT NULL THEN 1
        --     ELSE 0
        -- END AS buy_profit_override_applied_flag,

        'FORECAST' AS record_type,

                
        p.valid_material_signal_flag,
        p.material_signal_quality_reason,
        p.negligible_rolling_12m_wac_flag,
        p.negative_rolling_12m_wac_flag,
        p.invalid_buy_profit_rate_flag,

        COALESCE(ms.material_seasonal_factor, 1.0) AS material_seasonal_factor,
        COALESCE(ms.material_seasonality_eligible_flag, 0) AS material_seasonality_eligible_flag,

        COALESCE(pfs.product_family_seasonal_factor, 1.0) AS product_family_seasonal_factor,
        COALESCE(pfs.product_family_seasonality_eligible_flag, 0) AS product_family_seasonality_eligible_flag,



        -- Upward and Downward Seasonality
        ------------------------------------------------------------------------
        -- CASE
        --     WHEN COALESCE(ms.material_seasonality_eligible_flag, 0) = 1
        --         THEN 'MATERIAL_MONTH_OF_YEAR'
        --     WHEN COALESCE(pfs.product_family_seasonality_eligible_flag, 0) = 1
        --         THEN 'PRODUCT_FAMILY_MONTH_OF_YEAR'
        --     ELSE 'NO_SEASONALITY'
        -- END AS seasonality_source,

        -- CASE
        --     WHEN COALESCE(ms.material_seasonality_eligible_flag, 0) = 1
        --         THEN COALESCE(ms.material_seasonal_factor, 1.0)
        --     WHEN COALESCE(pfs.product_family_seasonality_eligible_flag, 0) = 1
        --         THEN COALESCE(pfs.product_family_seasonal_factor, 1.0)
        --     ELSE 1.0
        -- END AS selected_seasonal_factor

        --Upward and Downward Seasonality - Jan/Feb only
        ------------------------------------------------------------------------

        CASE
        WHEN MONTH(f.month_start_dt) IN (1, 2)
            AND COALESCE(ms.material_seasonality_eligible_flag, 0) = 1
            THEN 'MATERIAL_JAN_FEB'

        WHEN MONTH(f.month_start_dt) IN (1, 2)
            AND COALESCE(pfs.product_family_seasonality_eligible_flag, 0) = 1
            THEN 'PRODUCT_FAMILY_JAN_FEB'

        ELSE 'NO_SEASONALITY'
        END AS seasonality_source,

        CASE
            WHEN MONTH(f.month_start_dt) IN (1, 2)
                AND COALESCE(ms.material_seasonality_eligible_flag, 0) = 1
                THEN COALESCE(ms.material_seasonal_factor, 1.0)

            WHEN MONTH(f.month_start_dt) IN (1, 2)
                AND COALESCE(pfs.product_family_seasonality_eligible_flag, 0) = 1
                THEN COALESCE(pfs.product_family_seasonal_factor, 1.0)

            ELSE 1.0
        END AS selected_seasonal_factor

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_PARAMS_v7 p

    INNER JOIN future_months f
        ON p.run_id = f.run_id

    LEFT JOIN actual_monthly a
        ON p.mtrl_num = a.mtrl_num
       AND p.ndc_num = a.ndc_num
       AND f.month_start_dt = a.month_start_dt

  LEFT JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_MATERIAL_SEASONALITY_v7 ms
    ON p.run_id = ms.run_id
   AND p.eval_scope = ms.eval_scope
   AND p.mtrl_num = ms.mtrl_num
   AND p.ndc_num = ms.ndc_num
   AND MONTH(f.month_start_dt) = ms.month_num

LEFT JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_PRODUCT_FAMILY_SEASONALITY_v7 pfs
    ON p.run_id = pfs.run_id
   AND p.eval_scope = pfs.eval_scope
   AND UPPER(TRIM(p.product_family)) = UPPER(TRIM(pfs.product_family))
   AND UPPER(TRIM(p.manufacturer_name)) = UPPER(TRIM(pfs.manufacturer_name))
   AND MONTH(f.month_start_dt) = pfs.month_num  

),

forecast_rate_calc AS (
    SELECT
        run_id,
        eval_scope,

        jump_off_month,
        anchor_month,
        forecast_start_month,
        forecast_end_month,

        month_start_dt,

        mtrl_num,
        ndc_num,
        mtrl_nme_nvgton,

        cust_prod_category,

        manufacturer_id,
        manufacturer_name,

        thera_cls_cd_clean,
        thera_cls_dscr,
        therapeutic_class,

        product_family,
        sell_dscr,
        usa_patent_expiry,

        historical_wac_decrease_flag,
        wac_decrease_src,

        has_negative_buy_profit_history_flag,
        uat_exclusion_flag,
        include_in_uat_assessment_flag,

        forecast_segment,
        anchor_signal_status,
        anchor_history_bucket,
        needs_fallback_flag,

        forecast_parameter_source,
        forecast_parameter_source_rank,
        parameter_selection_reason,

        effective_wac_source,

        material_source_eligible_flag,
        material_carry_forward_eligible_flag,
        product_family_eligible_flag,
        manufacturer_eligible_flag,

        carry_forward_signal_quality,
        stale_carry_forward_flag,
        last_valid_material_month,
        months_since_last_valid_material_signal,

        parameter_support_material_cnt,
        parameter_support_rolling_12m_wac,

        observed_months_in_rolling_12m,
        full_12m_history_flag,
        has_material_12m_history_flag,
        material_history_bucket,

        lvm_observed_months_in_rolling_12m,
        lvm_full_12m_history_flag,
        lvm_has_material_12m_history_flag,
        lvm_material_history_bucket,

        parameter_effective_avg_monthly_wac_12m,

        actual_monthly_wac,
        dollarization_wac,
        actual_observed_month_flag,

        actual_monthly_buy_profit,
        actual_monthly_ffs,
        actual_monthly_vcd,
        actual_monthly_rdc,
        actual_monthly_other_buyside,

        actual_buy_profit_rate,
        actual_ffs_rate,
        actual_vcd_rate,
        actual_rdc_rate,
        actual_other_buyside_rate,

        base_forecast_buy_profit_rate,

        base_forecast_buy_profit_rate AS forecast_buy_profit_rate_before_seasonality,

        selected_seasonal_factor,
        seasonality_source,
        material_seasonal_factor,
        material_seasonality_eligible_flag,
        product_family_seasonal_factor,
        product_family_seasonality_eligible_flag,

        CASE
            WHEN selected_seasonal_factor IS NOT NULL
            THEN LEAST(
                    1.0,
                    GREATEST(
                        0.0,
                        base_forecast_buy_profit_rate * selected_seasonal_factor
                    )
                )
            ELSE LEAST(
                    1.0,
                    GREATEST(
                        0.0,
                        base_forecast_buy_profit_rate
                    )
                )
        END AS forecast_buy_profit_rate,

        CASE
            WHEN COALESCE(selected_seasonal_factor, 1.0) <> 1.0
            THEN 1
            ELSE 0
        END AS seasonality_applied_flag,

        CASE
            WHEN base_forecast_buy_profit_rate * COALESCE(selected_seasonal_factor, 1.0) < 0
            OR base_forecast_buy_profit_rate * COALESCE(selected_seasonal_factor, 1.0) > 1
            THEN 1
            ELSE 0
        END AS seasonality_rate_capped_flag,

        forecast_ffs_rate,
        forecast_vcd_rate,
        forecast_rdc_rate,
        effective_other_buyside_rate_12m,

                
        valid_material_signal_flag,
        material_signal_quality_reason,
        negligible_rolling_12m_wac_flag,
        negative_rolling_12m_wac_flag,
        invalid_buy_profit_rate_flag,

        record_type

    FROM forecast_base
),

forecast_calc AS (
    SELECT
        run_id,
        eval_scope,

        jump_off_month,
        anchor_month,
        forecast_start_month,
        forecast_end_month,

        month_start_dt,

        mtrl_num,
        ndc_num,
        mtrl_nme_nvgton,

        cust_prod_category,

        manufacturer_id,
        manufacturer_name,

        thera_cls_cd_clean,
        thera_cls_dscr,
        therapeutic_class,

        product_family,
        sell_dscr,
        usa_patent_expiry,

        historical_wac_decrease_flag,
        wac_decrease_src,

        has_negative_buy_profit_history_flag,
        uat_exclusion_flag,
        include_in_uat_assessment_flag,

        forecast_segment,
        anchor_signal_status,
        anchor_history_bucket,
        needs_fallback_flag,

        forecast_parameter_source,
        forecast_parameter_source_rank,
        parameter_selection_reason,

        effective_wac_source,

        material_source_eligible_flag,
        material_carry_forward_eligible_flag,
        product_family_eligible_flag,
        manufacturer_eligible_flag,

        carry_forward_signal_quality,
        stale_carry_forward_flag,
        last_valid_material_month,
        months_since_last_valid_material_signal,

        parameter_support_material_cnt,
        parameter_support_rolling_12m_wac,

        observed_months_in_rolling_12m,
        full_12m_history_flag,
        has_material_12m_history_flag,
        material_history_bucket,

        lvm_observed_months_in_rolling_12m,
        lvm_full_12m_history_flag,
        lvm_has_material_12m_history_flag,
        lvm_material_history_bucket,

        parameter_effective_avg_monthly_wac_12m,

        actual_monthly_wac,
        dollarization_wac,
        actual_observed_month_flag,

        actual_monthly_buy_profit,
        actual_monthly_ffs,
        actual_monthly_vcd,
        actual_monthly_rdc,
        actual_monthly_other_buyside,

        actual_buy_profit_rate,
        actual_ffs_rate,
        actual_vcd_rate,
        actual_rdc_rate,
        actual_other_buyside_rate,

        base_forecast_buy_profit_rate,
        forecast_buy_profit_rate_before_seasonality,

        selected_seasonal_factor,
        seasonality_source,
        seasonality_applied_flag,
        seasonality_rate_capped_flag,

        material_seasonal_factor,
        material_seasonality_eligible_flag,

        product_family_seasonal_factor,
        product_family_seasonality_eligible_flag,

        forecast_buy_profit_rate,

        forecast_ffs_rate,
        forecast_vcd_rate,
        forecast_rdc_rate,
        effective_other_buyside_rate_12m,

        forecast_buy_profit_rate * dollarization_wac AS forecast_monthly_buy_profit,
        forecast_ffs_rate * dollarization_wac AS forecast_monthly_ffs,
        forecast_vcd_rate * dollarization_wac AS forecast_monthly_vcd,
        forecast_rdc_rate * dollarization_wac AS forecast_monthly_rdc,

                
        valid_material_signal_flag,
        material_signal_quality_reason,
        negligible_rolling_12m_wac_flag,
        negative_rolling_12m_wac_flag,
        invalid_buy_profit_rate_flag,

        record_type

    FROM forecast_rate_calc
)

SELECT
    run_id,
    eval_scope,

    jump_off_month,
    anchor_month,
    forecast_start_month,
    forecast_end_month,

    month_start_dt,

    mtrl_num,
    ndc_num,
    mtrl_nme_nvgton,

    cust_prod_category,

    manufacturer_id,
    manufacturer_name,

    thera_cls_cd_clean,
    thera_cls_dscr,
    therapeutic_class,

    product_family,
    sell_dscr,
    usa_patent_expiry,

    historical_wac_decrease_flag,
    wac_decrease_src,

    has_negative_buy_profit_history_flag,
    uat_exclusion_flag,
    include_in_uat_assessment_flag,

    forecast_segment,
    anchor_signal_status,
    anchor_history_bucket,
    needs_fallback_flag,

    forecast_parameter_source,
    forecast_parameter_source_rank,
    parameter_selection_reason,

    effective_wac_source,

    material_source_eligible_flag,
    material_carry_forward_eligible_flag,
    product_family_eligible_flag,
    manufacturer_eligible_flag,

    carry_forward_signal_quality,
    stale_carry_forward_flag,
    last_valid_material_month,
    months_since_last_valid_material_signal,

    parameter_support_material_cnt,
    parameter_support_rolling_12m_wac,

    observed_months_in_rolling_12m,
    full_12m_history_flag,
    has_material_12m_history_flag,
    material_history_bucket,

    lvm_observed_months_in_rolling_12m,
    lvm_full_12m_history_flag,
    lvm_has_material_12m_history_flag,
    lvm_material_history_bucket,

    parameter_effective_avg_monthly_wac_12m,

    actual_monthly_wac,
    dollarization_wac,
    actual_observed_month_flag,

    actual_monthly_buy_profit,
    actual_monthly_ffs,
    actual_monthly_vcd,
    actual_monthly_rdc,
    actual_monthly_other_buyside,

    actual_buy_profit_rate,
    actual_ffs_rate,
    actual_vcd_rate,
    actual_rdc_rate,
    actual_other_buyside_rate,

    base_forecast_buy_profit_rate,
    forecast_buy_profit_rate_before_seasonality,

    selected_seasonal_factor,
    seasonality_source,
    seasonality_applied_flag,
    seasonality_rate_capped_flag,

    material_seasonal_factor,
    material_seasonality_eligible_flag,

    product_family_seasonal_factor,
    product_family_seasonality_eligible_flag,

    forecast_buy_profit_rate,
    forecast_ffs_rate,
    forecast_vcd_rate,
    forecast_rdc_rate,
    effective_other_buyside_rate_12m,

    forecast_monthly_buy_profit,
    forecast_monthly_ffs,
    forecast_monthly_vcd,
    forecast_monthly_rdc,

    forecast_monthly_buy_profit
      - forecast_monthly_ffs
      - forecast_monthly_vcd
      - forecast_monthly_rdc AS forecast_monthly_other_buyside,

    CASE
        WHEN dollarization_wac > 0
        THEN (
            forecast_monthly_buy_profit
              - forecast_monthly_ffs
              - forecast_monthly_vcd
              - forecast_monthly_rdc
        ) / dollarization_wac
        ELSE 0
    END AS forecast_other_buyside_rate,

            
    valid_material_signal_flag,
    material_signal_quality_reason,
    negligible_rolling_12m_wac_flag,
    negative_rolling_12m_wac_flag,
    invalid_buy_profit_rate_flag,

    record_type

FROM forecast_calc;



/* QC: Distribution of seasonality sources across all forecast rows.
   Useful for verifying how many materials received material-level,
   product-family-level, or no seasonality adjustment. */
SELECT
    seasonality_source,
    seasonality_applied_flag,

    COUNT(*) AS row_cnt,
    COUNT(DISTINCT CONCAT(mtrl_num, '||', COALESCE(ndc_num, 'UNKNOWN'))) AS material_ndc_cnt,

    SUM(dollarization_wac) AS total_wac,

    AVG(selected_seasonal_factor) AS avg_selected_seasonal_factor,
    MIN(selected_seasonal_factor) AS min_selected_seasonal_factor,
    MAX(selected_seasonal_factor) AS max_selected_seasonal_factor

FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_FORECAST_v7

GROUP BY
    seasonality_source,
    seasonality_applied_flag

ORDER BY
    row_cnt DESC;



--Qc
SELECT
    'v5_monthly_forecast' AS table_name,
    COUNT(*) AS row_cnt
FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_FORECAST_v5

UNION ALL

SELECT
    'v7_monthly_forecast' AS table_name,
    COUNT(*) AS row_cnt
FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_FORECAST_v7;


--QC
SELECT
    'v5_params' AS table_name,
    COUNT(*) AS row_cnt,
    COUNT(DISTINCT CONCAT(run_id, '||', eval_scope, '||', mtrl_num, '||', COALESCE(ndc_num, 'UNKNOWN'))) AS material_run_scope_cnt
FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_PARAMS_v5

UNION ALL

SELECT
    'v7_params' AS table_name,
    COUNT(*) AS row_cnt,
    COUNT(DISTINCT CONCAT(run_id, '||', eval_scope, '||', mtrl_num, '||', COALESCE(ndc_num, 'UNKNOWN'))) AS material_run_scope_cnt
FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_PARAMS_v7;


--QC
SELECT
    'v5_runs' AS table_name,
    COUNT(*) AS row_cnt,
    MIN(forecast_start_month) AS min_forecast_start_month,
    MAX(forecast_end_month) AS max_forecast_end_month
FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_RUNS_v5

UNION ALL

SELECT
    'v7_runs' AS table_name,
    COUNT(*) AS row_cnt,
    MIN(forecast_start_month) AS min_forecast_start_month,
    MAX(forecast_end_month) AS max_forecast_end_month
FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_RUNS_v7;


--QC
WITH v5 AS (
    SELECT
        run_id,
        eval_scope,
        month_start_dt,
        mtrl_num,
        ndc_num
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_FORECAST_v5
),

v7 AS (
    SELECT
        run_id,
        eval_scope,
        month_start_dt,
        mtrl_num,
        ndc_num
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_FORECAST_v7
)

SELECT
    v5.run_id,
    v5.eval_scope,
    v5.month_start_dt,
    COUNT(*) AS missing_row_cnt
FROM v5
LEFT ANTI JOIN v7
    ON v5.run_id = v7.run_id
   AND v5.eval_scope = v7.eval_scope
   AND v5.month_start_dt = v7.month_start_dt
   AND v5.mtrl_num = v7.mtrl_num
   AND COALESCE(v5.ndc_num, 'UNKNOWN') = COALESCE(v7.ndc_num, 'UNKNOWN')
GROUP BY
    v5.run_id,
    v5.eval_scope,
    v5.month_start_dt
ORDER BY
    missing_row_cnt DESC;


/* QC: Compare row counts and date ranges between current (v7) and prior (v5)
   versions of the forecast, params, and runs tables. Used during development
   to verify no materials were dropped during a pipeline version upgrade. */
--QC
SELECT
    'v5_monthly_forecast' AS table_name,
    COUNT(*) AS row_cnt
FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_FORECAST_v5

UNION ALL

SELECT
    'v7_monthly_forecast' AS table_name,
    COUNT(*) AS row_cnt
FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_FORECAST_v7;


/* QC: Verify params table row and material counts are consistent between v5 and v7. */
--QC
SELECT
    'v5_params' AS table_name,
    COUNT(*) AS row_cnt,
    COUNT(DISTINCT CONCAT(run_id, '||', eval_scope, '||', mtrl_num, '||', COALESCE(ndc_num, 'UNKNOWN'))) AS material_run_scope_cnt
FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_PARAMS_v5

UNION ALL

SELECT
    'v7_params' AS table_name,
    COUNT(*) AS row_cnt,
    COUNT(DISTINCT CONCAT(run_id, '||', eval_scope, '||', mtrl_num, '||', COALESCE(ndc_num, 'UNKNOWN'))) AS material_run_scope_cnt
FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_PARAMS_v7;


/* QC: Verify backtest run configurations are consistent across versions. */
--QC
SELECT
    'v5_runs' AS table_name,
    COUNT(*) AS row_cnt,
    MIN(forecast_start_month) AS min_forecast_start_month,
    MAX(forecast_end_month) AS max_forecast_end_month
FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_RUNS_v5

UNION ALL

SELECT
    'v7_runs' AS table_name,
    COUNT(*) AS row_cnt,
    MIN(forecast_start_month) AS min_forecast_start_month,
    MAX(forecast_end_month) AS max_forecast_end_month
FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_RUNS_v7;


/* QC: Anti-join to identify any forecast rows present in v5 but missing in v7,
   grouped by run/scope/month. Non-zero counts indicate materials were dropped. */
--QC
WITH v5 AS (
    SELECT
        run_id,
        eval_scope,
        month_start_dt,
        mtrl_num,
        ndc_num
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_FORECAST_v5
),

v7 AS (
    SELECT
        run_id,
        eval_scope,
        month_start_dt,
        mtrl_num,
        ndc_num
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_FORECAST_v7
)

SELECT
    v5.run_id,
    v5.eval_scope,
    v5.month_start_dt,
    COUNT(*) AS missing_row_cnt
FROM v5
LEFT ANTI JOIN v7
    ON v5.run_id = v7.run_id
   AND v5.eval_scope = v7.eval_scope
   AND v5.month_start_dt = v7.month_start_dt
   AND v5.mtrl_num = v7.mtrl_num
   AND COALESCE(v5.ndc_num, 'UNKNOWN') = COALESCE(v7.ndc_num, 'UNKNOWN')
GROUP BY
    v5.run_id,
    v5.eval_scope,
    v5.month_start_dt
ORDER BY
    missing_row_cnt DESC;


/* QC: Anti-join on params to confirm no materials lost their parameter assignment
   when upgrading from v5 to v7. */
--Qc
WITH v5 AS (
    SELECT
        run_id,
        eval_scope,
        mtrl_num,
        ndc_num
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_PARAMS_v5
),

v7 AS (
    SELECT
        run_id,
        eval_scope,
        mtrl_num,
        ndc_num
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_PARAMS_v7
)

SELECT
    v5.run_id,
    v5.eval_scope,
    COUNT(*) AS missing_param_cnt
FROM v5
LEFT ANTI JOIN v7
    ON v5.run_id = v7.run_id
   AND v5.eval_scope = v7.eval_scope
   AND v5.mtrl_num = v7.mtrl_num
   AND COALESCE(v5.ndc_num, 'UNKNOWN') = COALESCE(v7.ndc_num, 'UNKNOWN')
GROUP BY
    v5.run_id,
    v5.eval_scope
ORDER BY
    missing_param_cnt DESC;


-- DESCRIBE TABLE
-- uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_FORECAST_v7;


/* ---------------------------------------------------------------------
   STEP 8: COMBINE ACTUALS AND FORECASTS
   ---------------------------------------------------------------------

   Purpose:
     Create a single chronological monthly series per material/NDC that
     combines:
       - Pre-jump-off actuals (ACTUAL rows from the monthly panel, for
         months before the run's jump_off_month)
       - Post-jump-off forecasts (FORECAST rows from Step 7)

   This combined table is the input for Step 9's rolling 12M forecast
   window calculation. Having actuals and forecasts in one table allows
   the rolling window to seamlessly span the jump-off boundary, so the
   first forecast month's rolling 12M correctly includes the most recent
   actual months.

   Key design decisions:
     - Only materials that appear in the params table (Step 6B) are
       included. This scopes the actuals pull to the forecast universe.
     - Actuals use MONTH_START_DT < jump_off_month (strict less-than),
       so the anchor month itself is treated as a forecast month.
     - The 'ACTUAL' / 'FORECAST' record_type tag allows downstream steps
       to filter to forecast-only rows when needed (e.g., Step 9).
--------------------------------------------------------------------- */

CREATE OR REPLACE TABLE
uspd_analytics_den.analytics_gold.BUYSIDE_BT_COMBINED_MONTHLY_v7 AS

WITH params_materials AS (

    SELECT DISTINCT
        run_id,
        eval_scope,
        jump_off_month,
        MTRL_NUM,
        NDC_NUM
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_PARAMS_v7

),

actuals AS (

    SELECT

        p.run_id,
        p.eval_scope,
        p.jump_off_month,

        a.MTRL_NUM,
        a.NDC_NUM,
        a.MTRL_NME_NVGTON,
        a.CUST_PROD_CATEGORY,

        a.MANUFACTURER_ID,
        a.MANUFACTURER_NAME,

        a.THERA_CLS_CD_CLEAN,
        a.THERA_CLS_DSCR,
        a.THERAPEUTIC_CLASS,

        a.PRODUCT_FAMILY,
        a.usa_patent_expiry,

        a.historical_wac_decrease_flag,
        a.WAC_Decrease_Src,

        a.MONTH_START_DT,

        a.WAC             AS monthly_wac,
        a.BUY_PROFIT      AS monthly_buy_profit,
        a.FFS             AS monthly_ffs,
        a.VCD             AS monthly_vcd,
        a.RDC             AS monthly_rdc,
        a.OTHER_BUYSIDE   AS monthly_other_buyside,

        'ACTUAL' AS record_type,
        'ACTUAL' AS forecast_parameter_source

    FROM params_materials p

    INNER JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_PANEL_v7 a
        ON p.MTRL_NUM = a.MTRL_NUM
       AND p.NDC_NUM  = a.NDC_NUM

    WHERE a.MONTH_START_DT < p.jump_off_month

),

forecast AS (

    SELECT

        run_id,
        eval_scope,
        jump_off_month,

        MTRL_NUM,
        NDC_NUM,
        MTRL_NME_NVGTON,
        CUST_PROD_CATEGORY,

        MANUFACTURER_ID,
        MANUFACTURER_NAME,

        THERA_CLS_CD_CLEAN,
        THERA_CLS_DSCR,
        THERAPEUTIC_CLASS,

        PRODUCT_FAMILY,
        usa_patent_expiry,

        historical_wac_decrease_flag,
        WAC_Decrease_Src,

        MONTH_START_DT,

        actual_monthly_wac           AS monthly_wac,

        forecast_monthly_buy_profit  AS monthly_buy_profit,
        forecast_monthly_ffs         AS monthly_ffs,
        forecast_monthly_vcd         AS monthly_vcd,
        forecast_monthly_rdc         AS monthly_rdc,
        forecast_monthly_other_buyside
                                      AS monthly_other_buyside,

        record_type,
        forecast_parameter_source

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_FORECAST_v7

)

SELECT *
FROM actuals

UNION ALL

SELECT *
FROM forecast;




/* ---------------------------------------------------------------------
   STEP 9: ROLLING 12-MONTH FORECAST OUTPUT
   ---------------------------------------------------------------------

   Purpose:
     For each forecast month row, compute the rolling 12M sum of forecast
     and actual dollar values. This supports period-over-period comparisons
     and enables customers or analysts to assess model performance on a
     trailing-12-month basis rather than month-by-month.

   Implementation:
     Uses the combined actuals + forecasts table from Step 8 as input.
     The rolling window (ROWS BETWEEN 12 PRECEDING AND 1 PRECEDING) spans
     both actual and forecast months seamlessly — for a forecast month 6
     months after jump-off, the window contains ~6 actual months and ~6
     forecast months.

   Outputs beyond the rolling sums:
     forecast_buy_profit_rate_12m etc. — WAC-weighted rolling forecast rates
     rolling_full_window_flag          — 1 when all 12 prior months had positive WAC
     forecast_rolling_12m_tie_out_diff — Checks that component rates sum correctly
       (FFS + VCD + RDC + Other Buyside should equal Buy Profit; residual indicates
       a rounding or logic gap)

   Filter: WHERE record_type = 'FORECAST' — output contains only post-jump-off rows.
--------------------------------------------------------------------- */

CREATE OR REPLACE TABLE
uspd_analytics_den.analytics_gold.BUYSIDE_BT_ROLLING12_FORECAST_v7 AS

WITH rolling AS (

    SELECT

        run_id,
        eval_scope,
        jump_off_month,

        MTRL_NUM,
        NDC_NUM,
        MTRL_NME_NVGTON,
        CUST_PROD_CATEGORY,

        MANUFACTURER_ID,
        MANUFACTURER_NAME,

        THERA_CLS_CD_CLEAN,
        THERA_CLS_DSCR,
        THERAPEUTIC_CLASS,

        PRODUCT_FAMILY,
        usa_patent_expiry,

        historical_wac_decrease_flag,
        WAC_Decrease_Src,

        MONTH_START_DT,

        record_type,
        forecast_parameter_source,

        monthly_wac,
        monthly_buy_profit,
        monthly_ffs,
        monthly_vcd,
        monthly_rdc,
        monthly_other_buyside,

        /* ---------------------------------------------------------
           Rolling 12M Dollars
           --------------------------------------------------------- */

        SUM(monthly_wac) OVER (
            PARTITION BY run_id, eval_scope, MTRL_NUM, NDC_NUM
            ORDER BY MONTH_START_DT
            ROWS BETWEEN 12 PRECEDING AND 1 PRECEDING
        ) AS forecast_rolling_12m_wac,

        SUM(monthly_buy_profit) OVER (
            PARTITION BY run_id, eval_scope, MTRL_NUM, NDC_NUM
            ORDER BY MONTH_START_DT
            ROWS BETWEEN 12 PRECEDING AND 1 PRECEDING
        ) AS forecast_rolling_12m_buy_profit,

        SUM(monthly_ffs) OVER (
            PARTITION BY run_id, eval_scope, MTRL_NUM, NDC_NUM
            ORDER BY MONTH_START_DT
            ROWS BETWEEN 12 PRECEDING AND 1 PRECEDING
        ) AS forecast_rolling_12m_ffs,

        SUM(monthly_vcd) OVER (
            PARTITION BY run_id, eval_scope, MTRL_NUM, NDC_NUM
            ORDER BY MONTH_START_DT
            ROWS BETWEEN 12 PRECEDING AND 1 PRECEDING
        ) AS forecast_rolling_12m_vcd,

        SUM(monthly_rdc) OVER (
            PARTITION BY run_id, eval_scope, MTRL_NUM, NDC_NUM
            ORDER BY MONTH_START_DT
            ROWS BETWEEN 12 PRECEDING AND 1 PRECEDING
        ) AS forecast_rolling_12m_rdc,

        SUM(monthly_other_buyside) OVER (
            PARTITION BY run_id, eval_scope, MTRL_NUM, NDC_NUM
            ORDER BY MONTH_START_DT
            ROWS BETWEEN 12 PRECEDING AND 1 PRECEDING
        ) AS forecast_rolling_12m_other_buyside,

        /* ---------------------------------------------------------
           Diagnostic counts
           --------------------------------------------------------- */

        SUM(
            CASE
                WHEN monthly_wac > 0 THEN 1
                ELSE 0
            END
        ) OVER (
            PARTITION BY run_id, eval_scope, MTRL_NUM, NDC_NUM
            ORDER BY MONTH_START_DT
            ROWS BETWEEN 12 PRECEDING AND 1 PRECEDING
        ) AS rolling_observed_months

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_COMBINED_MONTHLY_v7

)

SELECT

    *,

    /* ---------------------------------------------------------
       Rolling Rates
       --------------------------------------------------------- */

    CASE
        WHEN forecast_rolling_12m_wac > 0
        THEN forecast_rolling_12m_buy_profit
             / forecast_rolling_12m_wac
    END AS forecast_buy_profit_rate_12m,

    CASE
        WHEN forecast_rolling_12m_wac > 0
        THEN forecast_rolling_12m_ffs
             / forecast_rolling_12m_wac
    END AS forecast_ffs_rate_12m,

    CASE
        WHEN forecast_rolling_12m_wac > 0
        THEN forecast_rolling_12m_vcd
             / forecast_rolling_12m_wac
    END AS forecast_vcd_rate_12m,

    CASE
        WHEN forecast_rolling_12m_wac > 0
        THEN forecast_rolling_12m_rdc
             / forecast_rolling_12m_wac
    END AS forecast_rdc_rate_12m,

    CASE
        WHEN forecast_rolling_12m_wac > 0
        THEN forecast_rolling_12m_other_buyside
             / forecast_rolling_12m_wac
    END AS forecast_other_buyside_rate_12m,

    /* ---------------------------------------------------------
       Window Quality Diagnostics
       --------------------------------------------------------- */

    CASE
        WHEN rolling_observed_months = 12
        THEN 1
        ELSE 0
    END AS rolling_full_window_flag,

    /* ---------------------------------------------------------
       Tie-out QC
       --------------------------------------------------------- */

    forecast_rolling_12m_ffs
      + forecast_rolling_12m_vcd
      + forecast_rolling_12m_rdc
      + forecast_rolling_12m_other_buyside
      - forecast_rolling_12m_buy_profit
      AS forecast_rolling_12m_tie_out_diff,

    CASE
        WHEN forecast_rolling_12m_wac > 0
        THEN
            (
                forecast_rolling_12m_ffs
              + forecast_rolling_12m_vcd
              + forecast_rolling_12m_rdc
              + forecast_rolling_12m_other_buyside
              - forecast_rolling_12m_buy_profit
            )
            / forecast_rolling_12m_wac
    END AS forecast_rate_tie_out_diff

FROM rolling

WHERE record_type = 'FORECAST';



/* ---------------------------------------------------------------------
   STEP 10: MONTHLY UAT EVALUATION DETAIL (RAW)
   ---------------------------------------------------------------------

   Purpose:
     Produce one evaluation row per run_id / eval_scope / material / NDC /
     forecast month. Joins the forecast output (Step 7) with the actual
     monthly panel to place actual values alongside forecast values on
     every row.

   This table is a direct pass-through from BUYSIDE_BT_MONTHLY_FORECAST_v7.
   It carries the forecast rates and actuals side-by-side and adds a few
   simple error metrics (rate pct error, dollar pct error). Nulls are
   intentionally preserved here — they are coalesced to zero in Step 10A
   (the CLEAN table).

   Primary evaluation metrics:
     buy_profit_rate_pct_error  — (forecast_rate - actual_rate) / |actual_rate|
     buy_profit_dollar_pct_error — (forecast_$ - actual_$) / |actual_$|
     ffs equivalents

   UAT scope is propagated via include_in_uat_assessment_flag from Step 6AB/6B.
   The final include_in_final_uat_flag is computed in Step 10A (CLEAN).
--------------------------------------------------------------------- */

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_v7 AS

SELECT
    run_id,
    eval_scope,
    jump_off_month,

    forecast_start_month,
    forecast_end_month,

    month_start_dt AS forecast_month,

    mtrl_num,
    ndc_num,

    mtrl_nme_nvgton,
    cust_prod_category,

    manufacturer_id,
    manufacturer_name,

    thera_cls_cd_clean,
    thera_cls_dscr,
    therapeutic_class,

    product_family,
    usa_patent_expiry,

    historical_wac_decrease_flag,
    wac_decrease_src,

    has_negative_buy_profit_history_flag,

    forecast_parameter_source,
    forecast_parameter_source_rank,
    parameter_selection_reason,

    base_forecast_buy_profit_rate,
    -- forecast_buy_profit_rate_before_override,
    forecast_buy_profit_rate_before_seasonality,

    -- buy_profit_override_applied_flag,
    -- buy_profit_override_type,
    -- buy_profit_override_value,
    -- buy_profit_override_month_num,
    -- buy_profit_override_reason,

    selected_seasonal_factor,
    seasonality_source,
    seasonality_applied_flag,
    seasonality_rate_capped_flag,

    material_seasonal_factor,
    material_seasonality_eligible_flag,

    product_family_seasonal_factor,
    product_family_seasonality_eligible_flag,

    uat_exclusion_flag,
    include_in_uat_assessment_flag,

    forecast_segment,
    anchor_signal_status,
    anchor_history_bucket,

    
    valid_material_signal_flag,
    material_signal_quality_reason,
    negligible_rolling_12m_wac_flag,
    negative_rolling_12m_wac_flag,
    invalid_buy_profit_rate_flag,


    actual_monthly_wac,

    actual_monthly_buy_profit,
    actual_monthly_ffs,
    actual_monthly_vcd,
    actual_monthly_rdc,
    actual_monthly_other_buyside,

    actual_buy_profit_rate,
    actual_ffs_rate,
    actual_vcd_rate,
    actual_rdc_rate,
    actual_other_buyside_rate,

    forecast_monthly_buy_profit,
    forecast_monthly_ffs,
    forecast_monthly_vcd,
    forecast_monthly_rdc,
    forecast_monthly_other_buyside,

    forecast_buy_profit_rate,

    -- post_override_rate_capped_flag,
    -- seasonality_rate_capped_flag,

    forecast_ffs_rate,
    forecast_vcd_rate,
    forecast_rdc_rate,
    forecast_other_buyside_rate,

    CASE
        WHEN actual_buy_profit_rate IS NOT NULL
         AND actual_buy_profit_rate <> 0
        THEN (forecast_buy_profit_rate - actual_buy_profit_rate) / ABS(actual_buy_profit_rate)
    END AS buy_profit_rate_pct_error,

    CASE
        WHEN actual_buy_profit_rate IS NOT NULL
         AND actual_buy_profit_rate <> 0
        THEN ABS((forecast_buy_profit_rate - actual_buy_profit_rate) / ABS(actual_buy_profit_rate))
    END AS buy_profit_rate_pct_abs_error,

    CASE
        WHEN actual_ffs_rate IS NOT NULL
         AND actual_ffs_rate <> 0
        THEN (forecast_ffs_rate - actual_ffs_rate) / ABS(actual_ffs_rate)
    END AS ffs_rate_pct_error,

    CASE
        WHEN actual_ffs_rate IS NOT NULL
         AND actual_ffs_rate <> 0
        THEN ABS((forecast_ffs_rate - actual_ffs_rate) / ABS(actual_ffs_rate))
    END AS ffs_rate_pct_abs_error,

    forecast_buy_profit_rate - actual_buy_profit_rate AS buy_profit_rate_error,

    ABS(forecast_buy_profit_rate - actual_buy_profit_rate) AS buy_profit_rate_abs_error,

    forecast_ffs_rate - actual_ffs_rate AS ffs_rate_error,

    ABS(forecast_ffs_rate - actual_ffs_rate) AS ffs_rate_abs_error,

    (forecast_buy_profit_rate - actual_buy_profit_rate) * actual_monthly_wac AS buy_profit_dollar_error,

    ABS((forecast_buy_profit_rate - actual_buy_profit_rate) * actual_monthly_wac) AS buy_profit_dollar_abs_error,

    (forecast_ffs_rate - actual_ffs_rate) * actual_monthly_wac AS ffs_dollar_error,

    ABS((forecast_ffs_rate - actual_ffs_rate) * actual_monthly_wac) AS ffs_dollar_abs_error,

    CASE
        WHEN actual_monthly_wac > 0 THEN 1
        ELSE 0
    END AS valid_rate_comparison_flag,

    CASE
        WHEN include_in_uat_assessment_flag = 1
         AND actual_monthly_wac > 0
         AND actual_buy_profit_rate IS NOT NULL
         AND actual_ffs_rate IS NOT NULL
        THEN 1
        ELSE 0
    END AS include_in_final_uat_flag

FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_FORECAST_v7;


--000000000003418068
-- select * from uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7 
-- where MTRL_NUM = '000000000003418068'
-- and run_id = 'BT_2025_01' and eval_scope = 'ALL_VALID_ROWS'
-- order by forecast_month

--Step 10A: Clean Monthly Evaluation Detail
/* ---------------------------------------------------------------------
   STEP 10A: CLEAN MONTHLY UAT EVALUATION DETAIL
   ---------------------------------------------------------------------

   Purpose:
     The primary evaluation output table. Transforms the raw EVAL_DETAIL
     table (Step 10) into a fully analysis-ready format with:
       - All nulls coalesced to appropriate defaults (0 for numerics,
         'UNKNOWN' for strings, sentinel dates for date fields)
       - Computed error metrics: rate point diff, rate pct diff, dollar diff,
         dollar pct diff, WAPE numerator/denominator fields
       - WAC-weighted product ranking (Top 100 vs REST) within each
         run_id + eval_scope, based on total actual WAC over the UAT period
       - The final include_in_final_uat_flag (= include_in_uat_assessment_flag
         AND actual_monthly_wac > 0 AND rates not null)
       - McKesson fiscal year label (April–March, so FY2026 = Apr 2025–Mar 2026)

   Top Product Definition:
     The top 100 material/NDC combos by total actual WAC within each
     run_id + eval_scope, among rows where include_in_final_uat_flag = 1.
     Ranks are computed in the product_ranked CTE and joined back.

   Key threshold config (config CTE):
     min_actual_rate_for_pct_diff   = 0.0001 — Minimum actual rate needed before
                                      computing a relative pct error (avoids div-by-zero
                                      on zero-rate months)
     min_actual_dollar_for_pct_diff = 1.0    — Minimum actual dollar amount before
                                      computing a relative dollar pct error
     top_product_n                  = 100    — Number of top products to flag

   Note: Commented-out columns (override flags) are preserved for reference but
   are disabled — the override framework is not active in v12.
--------------------------------------------------------------------- */
CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7 AS

WITH config AS (
    SELECT
        0.0001 AS min_actual_rate_for_pct_diff,
        1.0 AS min_actual_dollar_for_pct_diff,
        100 AS top_product_n
),

base AS (
    SELECT
        COALESCE(run_id, 'UNKNOWN') AS run_id,
        COALESCE(eval_scope, 'UNKNOWN') AS eval_scope,

        COALESCE(jump_off_month, TO_DATE('1900-01-01')) AS jump_off_month,
        COALESCE(forecast_start_month, TO_DATE('1900-01-01')) AS forecast_start_month,
        COALESCE(forecast_end_month, TO_DATE('1900-01-01')) AS forecast_end_month,
        COALESCE(forecast_month, TO_DATE('1900-01-01')) AS forecast_month,

        COALESCE(mtrl_num, 'UNKNOWN') AS mtrl_num,
        COALESCE(ndc_num, 'UNKNOWN') AS ndc_num,
        COALESCE(mtrl_nme_nvgton, 'UNKNOWN') AS mtrl_nme_nvgton,
        COALESCE(cust_prod_category, 'UNKNOWN') AS cust_prod_category,

        COALESCE(manufacturer_id, 'UNKNOWN') AS manufacturer_id,
        COALESCE(manufacturer_name, 'UNKNOWN') AS manufacturer_name,
        COALESCE(thera_cls_cd_clean, 'UNKNOWN') AS thera_cls_cd_clean,
        COALESCE(thera_cls_dscr, 'UNKNOWN') AS thera_cls_dscr,
        COALESCE(therapeutic_class, 'UNKNOWN') AS therapeutic_class,
        COALESCE(product_family, 'UNKNOWN') AS product_family,
        COALESCE(usa_patent_expiry, TO_DATE('1900-01-01')) AS usa_patent_expiry,

        COALESCE(historical_wac_decrease_flag, 0) AS historical_wac_decrease_flag,
        COALESCE(wac_decrease_src, 'NONE') AS wac_decrease_src,
        COALESCE(has_negative_buy_profit_history_flag, 0) AS has_negative_buy_profit_history_flag,

        COALESCE(forecast_parameter_source, 'UNKNOWN') AS forecast_parameter_source,
        COALESCE(forecast_parameter_source_rank, 99) AS forecast_parameter_source_rank,
        COALESCE(parameter_selection_reason, 'UNKNOWN') AS parameter_selection_reason,

        COALESCE(base_forecast_buy_profit_rate, 0) AS base_forecast_buy_profit_rate,
        COALESCE(forecast_buy_profit_rate_before_seasonality,0) AS forecast_buy_profit_rate_before_seasonality,

        COALESCE(selected_seasonal_factor,1.0) AS selected_seasonal_factor,
        COALESCE(seasonality_source,'NO_SEASONALITY') AS seasonality_source,
        COALESCE(seasonality_applied_flag,0)          AS seasonality_applied_flag,
        COALESCE(seasonality_rate_capped_flag,0)      AS seasonality_rate_capped_flag,
        COALESCE(material_seasonal_factor,1.0)        AS material_seasonal_factor,
        COALESCE(material_seasonality_eligible_flag,0) AS material_seasonality_eligible_flag,
        COALESCE(product_family_seasonal_factor,1.0)   AS product_family_seasonal_factor,
        COALESCE(product_family_seasonality_eligible_flag,0) AS product_family_seasonality_eligible_flag,

        COALESCE(uat_exclusion_flag, 'UNKNOWN') AS uat_exclusion_flag,
        COALESCE(include_in_uat_assessment_flag, 0) AS include_in_uat_assessment_flag,
        COALESCE(forecast_segment, 'UNKNOWN') AS forecast_segment,
        COALESCE(anchor_signal_status, 'UNKNOWN') AS anchor_signal_status,
        COALESCE(anchor_history_bucket, 'UNKNOWN') AS anchor_history_bucket,

        COALESCE(actual_monthly_wac, 0) AS actual_monthly_wac,

        COALESCE(actual_monthly_buy_profit, 0) AS actual_monthly_buy_profit,
        COALESCE(forecast_monthly_buy_profit, 0) AS forecast_monthly_buy_profit,

        COALESCE(actual_monthly_ffs, 0) AS actual_monthly_ffs,
        COALESCE(forecast_monthly_ffs, 0) AS forecast_monthly_ffs,

        COALESCE(actual_buy_profit_rate, 0) AS actual_buy_profit_rate,
        COALESCE(forecast_buy_profit_rate, 0) AS forecast_buy_profit_rate,
        -- seasonality_rate_capped_flag,
        COALESCE(actual_ffs_rate, 0) AS actual_ffs_rate,
        COALESCE(forecast_ffs_rate, 0) AS forecast_ffs_rate,

        -- CASE
        --     WHEN COALESCE(include_in_uat_assessment_flag, 0) = 1
        --      AND COALESCE(historical_wac_decrease_flag, 0) = 0
        --      AND COALESCE(has_negative_buy_profit_history_flag, 0) = 0
        --      AND COALESCE(actual_monthly_wac, 0) > 0
        --      AND actual_buy_profit_rate IS NOT NULL
        --      AND actual_ffs_rate IS NOT NULL
        --     THEN 1
        --     ELSE 0
        -- END AS include_in_final_uat_flag

        CASE
            WHEN COALESCE(include_in_uat_assessment_flag, 0) = 1
            AND COALESCE(actual_monthly_wac, 0) > 0
            AND actual_buy_profit_rate IS NOT NULL
            AND actual_ffs_rate IS NOT NULL
            THEN 1
            ELSE 0
        END AS include_in_final_uat_flag,

        
        valid_material_signal_flag,
        material_signal_quality_reason,
        negligible_rolling_12m_wac_flag,
        negative_rolling_12m_wac_flag,
        invalid_buy_profit_rate_flag


    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_v7
),

metrics AS (
    SELECT
        b.run_id,
        b.eval_scope,
        b.jump_off_month,
        b.forecast_start_month,
        b.forecast_end_month,
        b.forecast_month,

        b.mtrl_num,
        b.ndc_num,
        b.mtrl_nme_nvgton,
        b.cust_prod_category,

        b.manufacturer_id,
        b.manufacturer_name,
        b.thera_cls_cd_clean,
        b.thera_cls_dscr,
        b.therapeutic_class,
        b.product_family,
        b.usa_patent_expiry,

        b.forecast_parameter_source,
        b.forecast_parameter_source_rank,
        b.parameter_selection_reason,

        b.base_forecast_buy_profit_rate,
        -- b.forecast_buy_profit_rate_before_override,
        b.forecast_buy_profit_rate_before_seasonality,

        -- b.buy_profit_override_applied_flag,
        -- b.buy_profit_override_type,
        -- b.buy_profit_override_value,
        -- b.buy_profit_override_month_num,
        -- b.buy_profit_override_reason,

        b.selected_seasonal_factor,
        b.seasonality_source,
        b.seasonality_applied_flag,
        b.seasonality_rate_capped_flag,

        b.material_seasonal_factor,
        b.material_seasonality_eligible_flag,

        b.product_family_seasonal_factor,
        b.product_family_seasonality_eligible_flag,

        b.forecast_segment,
        b.anchor_signal_status,
        b.anchor_history_bucket,

        b.actual_monthly_wac,

        b.actual_buy_profit_rate,
        b.forecast_buy_profit_rate,
        -- b.post_override_rate_capped_flag,
        b.seasonality_rate_capped_flag,

        b.forecast_buy_profit_rate - b.actual_buy_profit_rate AS buy_profit_rate_point_diff,

        ABS(b.forecast_buy_profit_rate - b.actual_buy_profit_rate) AS buy_profit_rate_point_abs_diff,

        CASE
            WHEN ABS(b.actual_buy_profit_rate) >= c.min_actual_rate_for_pct_diff
            THEN 100.0 * (b.forecast_buy_profit_rate - b.actual_buy_profit_rate) / ABS(b.actual_buy_profit_rate)
            ELSE 0
        END AS buy_profit_rate_pct_diff,

        CASE
            WHEN ABS(b.actual_buy_profit_rate) >= c.min_actual_rate_for_pct_diff
            THEN 100.0 * ABS((b.forecast_buy_profit_rate - b.actual_buy_profit_rate) / ABS(b.actual_buy_profit_rate))
            ELSE 0
        END AS buy_profit_rate_pct_abs_diff,

        b.actual_monthly_buy_profit,
        b.forecast_monthly_buy_profit,

        b.forecast_monthly_buy_profit - b.actual_monthly_buy_profit AS buy_profit_dollar_diff,

        ABS(b.forecast_monthly_buy_profit - b.actual_monthly_buy_profit) AS buy_profit_dollar_abs_diff,

        CASE
            WHEN ABS(b.actual_monthly_buy_profit) >= c.min_actual_dollar_for_pct_diff
            THEN 100.0 * (b.forecast_monthly_buy_profit - b.actual_monthly_buy_profit) / ABS(b.actual_monthly_buy_profit)
            ELSE 0
        END AS buy_profit_dollar_pct_diff,

        CASE
            WHEN ABS(b.actual_monthly_buy_profit) >= c.min_actual_dollar_for_pct_diff
            THEN 100.0 * ABS((b.forecast_monthly_buy_profit - b.actual_monthly_buy_profit) / ABS(b.actual_monthly_buy_profit))
            ELSE 0
        END AS buy_profit_dollar_pct_abs_diff,

        b.actual_ffs_rate,
        b.forecast_ffs_rate,

        b.forecast_ffs_rate - b.actual_ffs_rate AS ffs_rate_point_diff,

        ABS(b.forecast_ffs_rate - b.actual_ffs_rate) AS ffs_rate_point_abs_diff,

        CASE
            WHEN ABS(b.actual_ffs_rate) >= c.min_actual_rate_for_pct_diff
            THEN 100.0 * (b.forecast_ffs_rate - b.actual_ffs_rate) / ABS(b.actual_ffs_rate)
            ELSE 0
        END AS ffs_rate_pct_diff,

        CASE
            WHEN ABS(b.actual_ffs_rate) >= c.min_actual_rate_for_pct_diff
            THEN 100.0 * ABS((b.forecast_ffs_rate - b.actual_ffs_rate) / ABS(b.actual_ffs_rate))
            ELSE 0
        END AS ffs_rate_pct_abs_diff,

        b.actual_monthly_ffs,
        b.forecast_monthly_ffs,

        b.forecast_monthly_ffs - b.actual_monthly_ffs AS ffs_dollar_diff,

        ABS(b.forecast_monthly_ffs - b.actual_monthly_ffs) AS ffs_dollar_abs_diff,

        CASE
            WHEN ABS(b.actual_monthly_ffs) >= c.min_actual_dollar_for_pct_diff
            THEN 100.0 * (b.forecast_monthly_ffs - b.actual_monthly_ffs) / ABS(b.actual_monthly_ffs)
            ELSE 0
        END AS ffs_dollar_pct_diff,

        CASE
            WHEN ABS(b.actual_monthly_ffs) >= c.min_actual_dollar_for_pct_diff
            THEN 100.0 * ABS((b.forecast_monthly_ffs - b.actual_monthly_ffs) / ABS(b.actual_monthly_ffs))
            ELSE 0
        END AS ffs_dollar_pct_abs_diff,

        -- b.seasonality_rate_capped_flag,

        b.historical_wac_decrease_flag,
        b.wac_decrease_src,
        b.has_negative_buy_profit_history_flag,
        b.uat_exclusion_flag,
        b.include_in_uat_assessment_flag,
        b.include_in_final_uat_flag

    FROM base b
    CROSS JOIN config c
),

product_wac AS (
    SELECT
        run_id,
        eval_scope,
        mtrl_num,
        ndc_num,

        SUM(actual_monthly_wac) AS product_total_actual_wac

    FROM metrics

    WHERE include_in_final_uat_flag = 1

    GROUP BY
        run_id,
        eval_scope,
        mtrl_num,
        ndc_num
),

product_ranked AS (
    SELECT
        p.run_id,
        p.eval_scope,
        p.mtrl_num,
        p.ndc_num,
        p.product_total_actual_wac,

        ROW_NUMBER() OVER (
            PARTITION BY p.run_id, p.eval_scope
            ORDER BY p.product_total_actual_wac DESC
        ) AS top_product_rank,

        SUM(p.product_total_actual_wac) OVER (
            PARTITION BY p.run_id, p.eval_scope
        ) AS run_scope_total_actual_wac

    FROM product_wac p
)

SELECT
    m.run_id,
    m.eval_scope,
    m.jump_off_month,
    m.forecast_start_month,
    m.forecast_end_month,
    m.forecast_month,

    CASE
    WHEN MONTH(m.forecast_month) BETWEEN 4 AND 12
        THEN CONCAT('FY', YEAR(m.forecast_month) + 1)
    ELSE CONCAT('FY', YEAR(m.forecast_month))
    END AS fiscal_year_label,

    m.mtrl_num,
    m.ndc_num,
    m.mtrl_nme_nvgton,
    m.cust_prod_category,

    m.manufacturer_id,
    m.manufacturer_name,
    m.thera_cls_cd_clean,
    m.thera_cls_dscr,
    m.therapeutic_class,
    m.product_family,
    m.usa_patent_expiry,

    m.forecast_parameter_source,
    m.forecast_parameter_source_rank,
    m.parameter_selection_reason,

    m.base_forecast_buy_profit_rate,
    -- m.forecast_buy_profit_rate_before_seasonality,

    -- m.buy_profit_override_applied_flag,
    -- m.buy_profit_override_type,
    -- m.buy_profit_override_value,
    -- m.buy_profit_override_month_num,
    -- m.buy_profit_override_reason,


    m.selected_seasonal_factor,
    m.seasonality_source,
    m.seasonality_applied_flag,
    m.seasonality_rate_capped_flag,
    m.forecast_buy_profit_rate_before_seasonality,
    m.material_seasonal_factor,
    m.product_family_seasonal_factor,


    m.forecast_segment,
    m.anchor_signal_status,
    m.anchor_history_bucket,

    m.actual_monthly_wac,

    m.actual_buy_profit_rate,
    m.forecast_buy_profit_rate,
    -- m.seasonality_rate_capped_flag,
    m.buy_profit_rate_point_diff,
    m.buy_profit_rate_point_abs_diff,
    m.buy_profit_rate_pct_diff,
    m.buy_profit_rate_pct_abs_diff,

    m.actual_monthly_buy_profit,
    m.forecast_monthly_buy_profit,
    m.buy_profit_dollar_diff,
    m.buy_profit_dollar_abs_diff,
    m.buy_profit_dollar_pct_diff,
    m.buy_profit_dollar_pct_abs_diff,

    m.actual_ffs_rate,
    m.forecast_ffs_rate,
    m.ffs_rate_point_diff,
    m.ffs_rate_point_abs_diff,
    m.ffs_rate_pct_diff,
    m.ffs_rate_pct_abs_diff,

    m.actual_monthly_ffs,
    m.forecast_monthly_ffs,
    m.ffs_dollar_diff,
    m.ffs_dollar_abs_diff,
    m.ffs_dollar_pct_diff,
    m.ffs_dollar_pct_abs_diff,

    m.buy_profit_dollar_abs_diff AS buy_profit_wape_numerator,
    m.ffs_dollar_abs_diff AS ffs_wape_numerator,
    m.actual_monthly_wac AS wape_denominator_actual_wac,

    CASE
        WHEN m.actual_monthly_wac > 0
        THEN m.buy_profit_dollar_abs_diff / m.actual_monthly_wac
        ELSE 0
    END AS row_buy_profit_wape_on_wac,

    CASE
        WHEN m.actual_monthly_wac > 0
        THEN m.ffs_dollar_abs_diff / m.actual_monthly_wac
        ELSE 0
    END AS row_ffs_wape_on_wac,

    COALESCE(r.product_total_actual_wac, 0) AS product_total_actual_wac,

    CASE
        WHEN COALESCE(r.run_scope_total_actual_wac, 0) > 0
        THEN COALESCE(r.product_total_actual_wac, 0) / r.run_scope_total_actual_wac
        ELSE 0
    END AS product_wac_pct_of_run_scope,

    COALESCE(r.top_product_rank, 0) AS top_product_rank,

    CASE
        WHEN COALESCE(r.top_product_rank, 0) BETWEEN 1 AND 100
        THEN 1
        ELSE 0
    END AS top_product_flag,

    m.historical_wac_decrease_flag,
    m.wac_decrease_src,
    m.has_negative_buy_profit_history_flag,
    m.uat_exclusion_flag,
    m.include_in_uat_assessment_flag,
    m.include_in_final_uat_flag

FROM metrics m

LEFT JOIN product_ranked r
    ON m.run_id = r.run_id
   AND m.eval_scope = r.eval_scope
   AND m.mtrl_num = r.mtrl_num
   AND m.ndc_num = r.ndc_num;


-----------------------------------------------------------------------------------------------------------------
-----------------------------------------------------------------------------------------------------------------

/* ---------------------------------------------------------------------
   STEP 10B: POST-ANCHOR BUY-RATE SHIFT FLAGS
   ---------------------------------------------------------------------

   Purpose:
     Identify materials where the buy-profit rate shifted materially AFTER
     the forecast anchor month — not because the model was wrong, but because
     a structural business or economic change happened after jump-off.

   Interpretation:
     These materials are expected to show high forecast error, but the error
     is attributable to an unforeseeable post-anchor shift, not to a
     methodology failure. This flag is used in UAT presentations to distinguish
     "model errors" from "structural change events."

   Algorithm (all five conditions must be met simultaneously):
     1) Pre-anchor observed months >= 6  (sufficient pre-anchor history)
     2) Post-anchor observed months >= 3  (enough post-anchor data to confirm shift)
     3) Pre-anchor WAC >= $1,000  (materiality threshold)
     4) Post-anchor WAC >= $1,000  (materiality threshold)
     5) |Post-anchor rate - Pre-anchor rate| >= 40 bps  (shift is large enough)
     6) |Selected base rate - Pre-anchor rate| <= 15 bps  (model was aligned to pre-anchor)
     7) Model rate is closer to pre-anchor rate than post-anchor rate

   Thresholds are defined in the config CTE and can be adjusted without
   touching the logic.

   Output:
     post_anchor_buy_rate_shift_flag   — 1 if all conditions above are met
     post_anchor_buy_rate_shift_reason — Human-readable explanation of which
                                         condition prevented flagging (or confirms
                                         the direction of the shift if flagged)

   Note: This table is joined onto EVAL_DETAIL_CLEAN in Step 10C. It does NOT
   modify forecast values.
--------------------------------------------------------------------- */

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_BT_POST_ANCHOR_SHIFT_FLAGS_v7 AS

WITH config AS (
    SELECT
        6 AS min_pre_anchor_month_cnt,
        3 AS min_post_anchor_month_cnt,
        1000.0 AS min_pre_anchor_wac,
        1000.0 AS min_post_anchor_wac,
        40.0 AS min_shift_bps,
        0.0015 AS max_selected_vs_pre_anchor_rate_gap
),

material_universe AS (
    SELECT
        run_id,
        eval_scope,

        jump_off_month,
        forecast_start_month,
        forecast_end_month,

        mtrl_num,
        ndc_num,

        MAX(mtrl_nme_nvgton) AS mtrl_nme_nvgton,
        MAX(product_family) AS product_family,
        MAX(manufacturer_id) AS manufacturer_id,
        MAX(manufacturer_name) AS manufacturer_name,

        MAX(forecast_parameter_source) AS forecast_parameter_source,
        MAX(parameter_selection_reason) AS parameter_selection_reason,
        MAX(anchor_signal_status) AS anchor_signal_status,
        MAX(anchor_history_bucket) AS anchor_history_bucket

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7

    WHERE include_in_final_uat_flag = 1

    GROUP BY
        run_id,
        eval_scope,
        jump_off_month,
        forecast_start_month,
        forecast_end_month,
        mtrl_num,
        ndc_num
),

selected_base_rate AS (
    SELECT
        run_id,
        eval_scope,
        mtrl_num,
        ndc_num,

        AVG(base_forecast_buy_profit_rate) AS selected_base_buy_profit_rate,

        AVG(forecast_buy_profit_rate) AS selected_final_buy_profit_rate

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7

    WHERE include_in_final_uat_flag = 1
      AND actual_monthly_wac > 0

    GROUP BY
        run_id,
        eval_scope,
        mtrl_num,
        ndc_num
),

pre_anchor_history AS (
    SELECT
        mu.run_id,
        mu.eval_scope,
        mu.mtrl_num,
        mu.ndc_num,

        COUNT(DISTINCT p.month_start_dt) AS pre_anchor_month_cnt,

        SUM(COALESCE(p.wac, 0)) AS pre_anchor_wac,
        SUM(COALESCE(p.buy_profit, 0)) AS pre_anchor_buy_profit,

        SUM(COALESCE(p.buy_profit, 0))
            / NULLIF(SUM(COALESCE(p.wac, 0)), 0) AS pre_anchor_buy_profit_rate_12m,

        AVG(
            CASE
                WHEN COALESCE(p.wac, 0) > 0
                THEN COALESCE(p.buy_profit, 0) / COALESCE(p.wac, 0)
            END
        ) AS pre_anchor_simple_avg_buy_profit_rate,

        PERCENTILE_APPROX(
            CASE
                WHEN COALESCE(p.wac, 0) > 0
                THEN COALESCE(p.buy_profit, 0) / COALESCE(p.wac, 0)
            END,
            0.50
        ) AS pre_anchor_median_buy_profit_rate

    FROM material_universe mu

    INNER JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_PANEL_v7 p
        ON mu.mtrl_num = p.mtrl_num
       AND COALESCE(mu.ndc_num, 'UNKNOWN') = COALESCE(p.ndc_num, 'UNKNOWN')
       AND p.month_start_dt >= ADD_MONTHS(mu.jump_off_month, -12)
       AND p.month_start_dt < mu.jump_off_month

    WHERE COALESCE(p.observed_month_flag, 0) = 1
      AND COALESCE(p.wac, 0) > 0
      AND COALESCE(p.buy_profit, 0) IS NOT NULL

    GROUP BY
        mu.run_id,
        mu.eval_scope,
        mu.mtrl_num,
        mu.ndc_num
),

post_anchor_actuals AS (
    SELECT
        mu.run_id,
        mu.eval_scope,
        mu.mtrl_num,
        mu.ndc_num,

        COUNT(DISTINCT p.month_start_dt) AS post_anchor_month_cnt,

        SUM(COALESCE(p.wac, 0)) AS post_anchor_wac,
        SUM(COALESCE(p.buy_profit, 0)) AS post_anchor_buy_profit,

        SUM(COALESCE(p.buy_profit, 0))
            / NULLIF(SUM(COALESCE(p.wac, 0)), 0) AS post_anchor_buy_profit_rate

    FROM material_universe mu

    INNER JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_PANEL_v7 p
        ON mu.mtrl_num = p.mtrl_num
       AND COALESCE(mu.ndc_num, 'UNKNOWN') = COALESCE(p.ndc_num, 'UNKNOWN')
       AND p.month_start_dt >= mu.jump_off_month
       AND p.month_start_dt <= LEAST(mu.forecast_end_month, TO_DATE('2026-06-01'))

    WHERE COALESCE(p.observed_month_flag, 0) = 1
      AND COALESCE(p.wac, 0) > 0
      AND COALESCE(p.buy_profit, 0) IS NOT NULL

    GROUP BY
        mu.run_id,
        mu.eval_scope,
        mu.mtrl_num,
        mu.ndc_num
),

joined AS (
    SELECT
        mu.run_id,
        mu.eval_scope,
        mu.jump_off_month,
        mu.forecast_start_month,
        mu.forecast_end_month,

        mu.mtrl_num,
        mu.ndc_num,
        mu.mtrl_nme_nvgton,
        mu.product_family,
        mu.manufacturer_id,
        mu.manufacturer_name,

        mu.forecast_parameter_source,
        mu.parameter_selection_reason,
        mu.anchor_signal_status,
        mu.anchor_history_bucket,

        sr.selected_base_buy_profit_rate,
        sr.selected_final_buy_profit_rate,

        pre.pre_anchor_month_cnt,
        pre.pre_anchor_wac,
        pre.pre_anchor_buy_profit,
        pre.pre_anchor_buy_profit_rate_12m,
        pre.pre_anchor_simple_avg_buy_profit_rate,
        pre.pre_anchor_median_buy_profit_rate,

        post.post_anchor_month_cnt,
        post.post_anchor_wac,
        post.post_anchor_buy_profit,
        post.post_anchor_buy_profit_rate

    FROM material_universe mu

    LEFT JOIN selected_base_rate sr
        ON mu.run_id = sr.run_id
       AND mu.eval_scope = sr.eval_scope
       AND mu.mtrl_num = sr.mtrl_num
       AND COALESCE(mu.ndc_num, 'UNKNOWN') = COALESCE(sr.ndc_num, 'UNKNOWN')

    LEFT JOIN pre_anchor_history pre
        ON mu.run_id = pre.run_id
       AND mu.eval_scope = pre.eval_scope
       AND mu.mtrl_num = pre.mtrl_num
       AND COALESCE(mu.ndc_num, 'UNKNOWN') = COALESCE(pre.ndc_num, 'UNKNOWN')

    LEFT JOIN post_anchor_actuals post
        ON mu.run_id = post.run_id
       AND mu.eval_scope = post.eval_scope
       AND mu.mtrl_num = post.mtrl_num
       AND COALESCE(mu.ndc_num, 'UNKNOWN') = COALESCE(post.ndc_num, 'UNKNOWN')
),

scored AS (
    SELECT
        j.*,

        j.post_anchor_buy_profit_rate
            - j.pre_anchor_buy_profit_rate_12m AS post_anchor_rate_shift,

        10000.0 *
        (
            j.post_anchor_buy_profit_rate
            - j.pre_anchor_buy_profit_rate_12m
        ) AS post_anchor_rate_shift_bps,

        10000.0 *
        (
            j.selected_base_buy_profit_rate
            - j.pre_anchor_buy_profit_rate_12m
        ) AS selected_base_vs_pre_anchor_bps,

        10000.0 *
        (
            j.selected_base_buy_profit_rate
            - j.post_anchor_buy_profit_rate
        ) AS selected_base_vs_post_anchor_bps,

        ABS(
            j.selected_base_buy_profit_rate
            - j.pre_anchor_buy_profit_rate_12m
        ) AS selected_base_vs_pre_anchor_abs_rate_gap,

        ABS(
            j.selected_base_buy_profit_rate
            - j.post_anchor_buy_profit_rate
        ) AS selected_base_vs_post_anchor_abs_rate_gap

    FROM joined j
)

SELECT
    s.run_id,
    s.eval_scope,
    s.jump_off_month,
    s.forecast_start_month,
    s.forecast_end_month,

    s.mtrl_num,
    s.ndc_num,
    s.mtrl_nme_nvgton,
    s.product_family,
    s.manufacturer_id,
    s.manufacturer_name,

    s.forecast_parameter_source,
    s.parameter_selection_reason,
    s.anchor_signal_status,
    s.anchor_history_bucket,

    s.selected_base_buy_profit_rate,
    s.selected_final_buy_profit_rate,

    s.pre_anchor_month_cnt,
    s.pre_anchor_wac,
    s.pre_anchor_buy_profit,
    s.pre_anchor_buy_profit_rate_12m,
    s.pre_anchor_simple_avg_buy_profit_rate,
    s.pre_anchor_median_buy_profit_rate,

    s.post_anchor_month_cnt,
    s.post_anchor_wac,
    s.post_anchor_buy_profit,
    s.post_anchor_buy_profit_rate,

    s.post_anchor_rate_shift,
    s.post_anchor_rate_shift_bps,
    s.selected_base_vs_pre_anchor_bps,
    s.selected_base_vs_post_anchor_bps,

    s.selected_base_vs_pre_anchor_abs_rate_gap,
    s.selected_base_vs_post_anchor_abs_rate_gap,

    CASE
        WHEN s.pre_anchor_month_cnt >= c.min_pre_anchor_month_cnt
         AND s.post_anchor_month_cnt >= c.min_post_anchor_month_cnt
         AND COALESCE(s.pre_anchor_wac, 0) >= c.min_pre_anchor_wac
         AND COALESCE(s.post_anchor_wac, 0) >= c.min_post_anchor_wac

         AND ABS(s.post_anchor_rate_shift_bps) >= c.min_shift_bps

         AND s.selected_base_vs_pre_anchor_abs_rate_gap
                <= c.max_selected_vs_pre_anchor_rate_gap

         AND s.selected_base_vs_pre_anchor_abs_rate_gap
                < s.selected_base_vs_post_anchor_abs_rate_gap

        THEN 1
        ELSE 0
    END AS post_anchor_buy_rate_shift_flag,

    CASE
        WHEN COALESCE(s.pre_anchor_month_cnt, 0) < c.min_pre_anchor_month_cnt
            THEN 'INSUFFICIENT_PRE_ANCHOR_HISTORY'

        WHEN COALESCE(s.post_anchor_month_cnt, 0) < c.min_post_anchor_month_cnt
            THEN 'INSUFFICIENT_POST_ANCHOR_HISTORY'

        WHEN COALESCE(s.pre_anchor_wac, 0) < c.min_pre_anchor_wac
            THEN 'LOW_PRE_ANCHOR_WAC'

        WHEN COALESCE(s.post_anchor_wac, 0) < c.min_post_anchor_wac
            THEN 'LOW_POST_ANCHOR_WAC'

        WHEN ABS(COALESCE(s.post_anchor_rate_shift_bps, 0)) < c.min_shift_bps
            THEN 'NO_MATERIAL_POST_ANCHOR_RATE_SHIFT'

        WHEN COALESCE(s.selected_base_vs_pre_anchor_abs_rate_gap, 999)
                > c.max_selected_vs_pre_anchor_rate_gap
            THEN 'FORECAST_NOT_ALIGNED_TO_PRE_ANCHOR_RATE'

        WHEN COALESCE(s.selected_base_vs_pre_anchor_abs_rate_gap, 999)
                >= COALESCE(s.selected_base_vs_post_anchor_abs_rate_gap, 999)
            THEN 'FORECAST_NOT_CLOSER_TO_PRE_ANCHOR_RATE'

        WHEN s.post_anchor_buy_profit_rate > s.pre_anchor_buy_profit_rate_12m
            THEN 'POST_ANCHOR_BUY_RATE_INCREASE'

        WHEN s.post_anchor_buy_profit_rate < s.pre_anchor_buy_profit_rate_12m
            THEN 'POST_ANCHOR_BUY_RATE_DECREASE'

        ELSE 'POST_ANCHOR_BUY_RATE_SHIFT'
    END AS post_anchor_buy_rate_shift_reason

FROM scored s
CROSS JOIN config c;

-----------------------------------------------------------------------------
-----------------------------------------------------------------------------
/* ---------------------------------------------------------------------
   STEP 10C: CLEAN MONTHLY UAT EVALUATION DETAIL WITH SHIFT FLAGS
   ---------------------------------------------------------------------

   Purpose:
     Produce the final, analysis-ready evaluation table used by the dashboard
     and all downstream QC queries. Joins the post-anchor shift flags from
     Step 10B onto every row of BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7.

   What this adds over the CLEAN table:
     post_anchor_buy_rate_shift_flag   — 1 if material experienced a post-anchor
                                         structural rate shift (from Step 10B)
     post_anchor_buy_rate_shift_reason — Why flagged or not flagged
     pre_anchor_buy_profit_rate_12m    — WAC-weighted rate in the 12M pre-anchor window
     pre_anchor_simple_avg_buy_profit_rate — Simple average of monthly rates pre-anchor
     pre_anchor_median_buy_profit_rate — Median monthly rate pre-anchor
     post_anchor_buy_profit_rate       — WAC-weighted rate post-anchor (through Jun 2026)
     post_anchor_rate_shift_bps        — Magnitude of the rate shift in bps
     selected_base_vs_pre/post_anchor_bps — How close the model rate was to each period
     post_anchor_pre/post_month_cnt    — Observed months in each period

   Important:
     This table does NOT change any forecast or actual values.
     It is a diagnostic enrichment only — use it for presentations and
     failure analysis, not for re-scoring accuracy.

   This is the primary source table for:
     - The dashboard product-level accuracy tab
     - QC queries analyzing post-anchor shift magnitude and coverage
     - BUYSIDE_BT_NEGOTIATION_CANDIDATES (structural change candidates)
     - UAT failure explanation tables
--------------------------------------------------------------------- */

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7_SHIFT AS

SELECT
    e.*,

    COALESCE(
        s.post_anchor_buy_rate_shift_flag,
        0
    ) AS post_anchor_buy_rate_shift_flag,

    COALESCE(
        s.post_anchor_buy_rate_shift_reason,
        'NO_POST_ANCHOR_SHIFT'
    ) AS post_anchor_buy_rate_shift_reason,

    COALESCE(
        s.pre_anchor_buy_profit_rate_12m,
        0
    ) AS pre_anchor_buy_profit_rate_12m,

    COALESCE(
        s.pre_anchor_simple_avg_buy_profit_rate,
        0
    ) AS pre_anchor_simple_avg_buy_profit_rate,

    COALESCE(
        s.pre_anchor_median_buy_profit_rate,
        0
    ) AS pre_anchor_median_buy_profit_rate,

    COALESCE(
        s.post_anchor_buy_profit_rate,
        0
    ) AS post_anchor_buy_profit_rate,

    COALESCE(
        s.post_anchor_rate_shift,
        0
    ) AS post_anchor_rate_shift,

    COALESCE(
        s.post_anchor_rate_shift_bps,
        0
    ) AS post_anchor_rate_shift_bps,

    COALESCE(
        s.selected_base_vs_pre_anchor_bps,
        0
    ) AS selected_base_vs_pre_anchor_bps,

    COALESCE(
        s.selected_base_vs_post_anchor_bps,
        0
    ) AS selected_base_vs_post_anchor_bps,

    COALESCE(
        s.selected_base_vs_pre_anchor_abs_rate_gap,
        0
    ) AS selected_base_vs_pre_anchor_abs_rate_gap,

    COALESCE(
        s.selected_base_vs_post_anchor_abs_rate_gap,
        0
    ) AS selected_base_vs_post_anchor_abs_rate_gap,

    COALESCE(
        s.pre_anchor_month_cnt,
        0
    ) AS post_anchor_pre_month_cnt,

    COALESCE(
        s.post_anchor_month_cnt,
        0
    ) AS post_anchor_post_month_cnt,

    COALESCE(
        s.pre_anchor_wac,
        0
    ) AS post_anchor_pre_wac,

    COALESCE(
        s.post_anchor_wac,
        0
    ) AS post_anchor_post_wac,

    COALESCE(
        s.pre_anchor_buy_profit,
        0
    ) AS post_anchor_pre_buy_profit,

    COALESCE(
        s.post_anchor_buy_profit,
        0
    ) AS post_anchor_post_buy_profit

FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7 e

LEFT JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_POST_ANCHOR_SHIFT_FLAGS_v7 s
    ON e.run_id = s.run_id
   AND e.eval_scope = s.eval_scope
   AND e.mtrl_num = s.mtrl_num
   AND COALESCE(e.ndc_num, 'UNKNOWN') = COALESCE(s.ndc_num, 'UNKNOWN');


/* =============================================================================
   FORWARD SCORING PIPELINE (Steps 11A–11G)
   =============================================================================

   Overview:
     Steps 11A–11G produce the live production forecast ("forward score") for
     the next 60 months, using the same rate methodology validated in the backtest.
     This is distinct from the backtest steps above — the backtest evaluated
     historical accuracy; the forward score generates the actual business forecast.

   Key differences from the backtest:
     - The anchor month is dynamically derived as the most recent month with
       observed actuals (not hardcoded like BT_2024_01, BT_2025_01 etc.).
     - The rate window switches between ROLLING_12M (if jump-off month <= June)
       and YTD (if jump-off month > June).
     - The forecast horizon is always the next 60 months from today.
     - There is no eval_scope concept — this is a production score, not a
       backtest evaluation. No WAC decrease exclusion is applied.

   Step summary:
     11A: Config — defines run metadata, rate window, and seasonality thresholds
     11B: Universe — pulls anchor-month material universe from the monthly panel
     11C: Params — assigns base forecast rates using MATERIAL / PRODUCT_FAMILY /
          MANUFACTURER / ZERO_DEFAULT hierarchy (same as backtest, simplified)
     11D: Material Jan/Feb seasonality
     11E: Product-family Jan/Feb seasonality
     11F: Month template — 60-month forward calendar scaffold
     11G: Final score table — one row per material/NDC/forecast month

   =============================================================================
*/

select * from uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_SCORE_CONFIG_v7b

--    UPDATED STEP 11A: FORWARD BUYSIDE SCORE CONFIG  —  3 JUMP-OFF POINTS
--    ================================================================================

--    Change summary (v15 → v16):
--      Previously this config produced a single row keyed to the current month
--      (jump_off_month = CURRENT_DATE truncated to month).

--      It now produces THREE rows, one for each of the three required jump-off points:

--        SCORE_2025_08  — Jump-off 2025-08, anchor 2025-07 (prior-year comparison)
--        SCORE_2026_07  — Jump-off 2026-07, anchor 2026-06 (prior-month comparison)
--        SCORE_2026_08  — Jump-off 2026-08, anchor 2026-07 (current live score)

--    All downstream steps (11B–11G) join on score_run_id, so they fan out
--    automatically to produce three parallel scoring runs in a single pipeline
--    execution. The final BUYSIDE_FORECASTS table unions all three runs; the
--    fcst_origin_year_month column identifies which jump-off each row belongs to.

--    Rate window method per jump-off:
--      Month <= 6  → ROLLING_12M (anchor month - 11 months through anchor month)
--      Month >  6  → YTD         (Jan of the jump-off year through anchor month)

--    Jump-off 2025-08: month 8 > 6 → YTD → Jan 2025 through Jul 2025
--    Jump-off 2026-07: month 7 > 6 → YTD → Jan 2026 through Jun 2026
--    Jump-off 2026-08: month 8 > 6 → YTD → Jan 2026 through Jul 2026

--    Anchor month per jump-off = jump_off_month - 1 month, verified against
--    the monthly panel's latest observed month for that period.
    
--  STEP 11A: FORWARD BUYSIDE SCORE CONFIG  (3 jump-off version)

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_SCORE_CONFIG_v7b AS

WITH

/* -----------------------------------------------------------------------
   Define the three jump-off months explicitly.
   These are the first forecast months for each run — i.e., the first
   month for which no actuals exist at the time the model was run.
   Anchor month = jump_off - 1 month = last month with observed actuals.
----------------------------------------------------------------------- */
jump_off_seeds AS (
    SELECT 'SCORE_2025_08' AS score_run_id, TO_DATE('2025-08-01') AS jump_off_month
    UNION ALL
    SELECT 'SCORE_2026_07' AS score_run_id, TO_DATE('2026-07-01') AS jump_off_month
    UNION ALL
    SELECT 'SCORE_2026_08' AS score_run_id, TO_DATE('2026-08-01') AS jump_off_month
),

/* -----------------------------------------------------------------------
   For each jump-off, derive the anchor month as the most recent observed
   month in the monthly panel that is strictly before the jump-off month.
   This guards against a jump-off month that is not yet fully loaded.
----------------------------------------------------------------------- */
latest_actual_per_run AS (
    SELECT
        j.score_run_id,
        j.jump_off_month,
        MAX(p.month_start_dt) AS anchor_month
    FROM jump_off_seeds j
    INNER JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_PANEL_v7 p
        ON p.month_start_dt < j.jump_off_month
       AND COALESCE(p.observed_month_flag, 0) = 1
    GROUP BY
        j.score_run_id,
        j.jump_off_month
),

config AS (
    SELECT
        score_run_id,
        CURRENT_DATE()                         AS score_generation_dt,

        jump_off_month,
        anchor_month,

        /* Forecast window: starts the month after jump-off, runs 60 months */
        jump_off_month                       AS forecast_start_month,
        ADD_MONTHS(jump_off_month, 60)         AS forecast_end_month,

        /* Rate window method: YTD if jump-off month > June, else ROLLING_12M */
        CASE
            WHEN MONTH(jump_off_month) <= 6
                THEN 'ROLLING_12M'
            ELSE 'YTD'
        END AS score_rate_method,

        /* Rate window start:
             ROLLING_12M → anchor_month - 11 months (12-month trailing window)
             YTD         → Jan 1 of the jump-off year                          */
        CASE
            WHEN MONTH(jump_off_month) <= 6
                THEN ADD_MONTHS(anchor_month, -11)
            ELSE TO_DATE(CONCAT(CAST(YEAR(jump_off_month) AS STRING), '-01-01'))
        END AS rate_window_start_month,

        /* Rate window end is always the anchor month */
        anchor_month AS rate_window_end_month,

        /* Seasonality thresholds — unchanged from v7 */
        2      AS min_material_seasonal_month_obs_cnt,
        12     AS min_material_seasonal_total_obs_cnt,
        100.0  AS min_material_seasonal_month_wac,
        1000.0 AS min_material_seasonal_total_wac,

        6       AS min_family_seasonal_month_obs_cnt,
        24      AS min_family_seasonal_total_obs_cnt,
        1000.0  AS min_family_seasonal_month_wac,
        10000.0 AS min_family_seasonal_total_wac,

        0.0001 AS min_overall_rate,
        0.50   AS min_seasonal_factor,
        2.00   AS max_seasonal_factor

    FROM latest_actual_per_run
)

SELECT
    score_run_id,
    score_generation_dt,
    jump_off_month,
    anchor_month,
    forecast_start_month,
    forecast_end_month,
    score_rate_method,
    rate_window_start_month,
    rate_window_end_month,

    min_material_seasonal_month_obs_cnt,
    min_material_seasonal_total_obs_cnt,
    min_material_seasonal_month_wac,
    min_material_seasonal_total_wac,

    min_family_seasonal_month_obs_cnt,
    min_family_seasonal_total_obs_cnt,
    min_family_seasonal_month_wac,
    min_family_seasonal_total_wac,

    min_overall_rate,
    min_seasonal_factor,
    max_seasonal_factor

FROM config

ORDER BY jump_off_month;


--select * from uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_SCORE_CONFIG_v7b

/* STEP 11B: FORWARD SCORE MATERIAL UNIVERSE
   Pull all materials present in the monthly panel as of the anchor month.
   This is the full set of materials that will receive a forward score.
   Snapshot-joins to the panel at the anchor_month to get the current
   anchor-month WAC and buy-profit values for each material/NDC. */
-- STEP 11B: FORWARD SCORE MATERIAL UNIVERSE

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_SCORE_UNIVERSE_v7 AS

WITH cfg AS (
    SELECT
        score_run_id,
        score_generation_dt,
        jump_off_month,
        anchor_month,
        forecast_start_month,
        forecast_end_month,
        score_rate_method,
        rate_window_start_month,
        rate_window_end_month
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_SCORE_CONFIG_v7b
),

anchor_universe AS (
    SELECT
        cfg.score_run_id,
        cfg.score_generation_dt,
        cfg.jump_off_month,
        cfg.anchor_month,
        cfg.forecast_start_month,
        cfg.forecast_end_month,
        cfg.score_rate_method,
        cfg.rate_window_start_month,
        cfg.rate_window_end_month,

        p.mtrl_num,
        p.ndc_num,
        p.mtrl_nme_nvgton,

        p.cust_prod_category,
        p.manufacturer_id,
        p.manufacturer_name,

        p.thera_cls_cd_clean,
        p.thera_cls_dscr,
        p.therapeutic_class,

        p.product_family,
        p.sell_dscr,
        p.usa_patent_expiry,

        COALESCE(p.wac, 0) AS anchor_month_wac,
        COALESCE(p.buy_profit, 0) AS anchor_month_buy_profit,
        COALESCE(p.ffs, 0) AS anchor_month_ffs,
        COALESCE(p.vcd, 0) AS anchor_month_vcd,
        COALESCE(p.rdc, 0) AS anchor_month_rdc,
        COALESCE(p.other_buyside, 0) AS anchor_month_other_buyside,

        COALESCE(p.observed_month_flag, 0) AS anchor_observed_month_flag

    FROM cfg

    INNER JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_PANEL_v7 p
        ON p.month_start_dt = cfg.anchor_month
)

SELECT
    score_run_id,
    score_generation_dt,
    jump_off_month,
    anchor_month,
    forecast_start_month,
    forecast_end_month,
    score_rate_method,
    rate_window_start_month,
    rate_window_end_month,

    mtrl_num,
    ndc_num,
    mtrl_nme_nvgton,

    cust_prod_category,
    manufacturer_id,
    manufacturer_name,

    thera_cls_cd_clean,
    thera_cls_dscr,
    therapeutic_class,

    product_family,
    sell_dscr,
    usa_patent_expiry,

    anchor_month_wac,
    anchor_month_buy_profit,
    anchor_month_ffs,
    anchor_month_vcd,
    anchor_month_rdc,
    anchor_month_other_buyside,

    anchor_observed_month_flag

FROM anchor_universe;


--
-- select mtrl_num, jump_off_month, forecast_Start_month
--  from uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_SCORE_UNIVERSE_v7 order by mtrl_num, jump_off_month, forecast_Start_month


-- select mtrl_num, jump_off_month, forecast_Start_month from uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_SCORE_PARAMS_v7 order by mtrl_num, jump_off_month, forecast_Start_month;

/* STEP 11C: FORWARD SCORE BASE RATE PARAMETERS
   Assign the base forecast buy-profit rate for each material in the forward
   score universe. Uses the same MATERIAL → PRODUCT_FAMILY → MANUFACTURER →
   ZERO_DEFAULT hierarchy as the backtest (Step 6B), but without carry-forward
   logic (no look-back beyond the rate window) and without eval_scope variants.
   The rate window is defined by rate_window_start_month / rate_window_end_month
   from the config (either rolling 12M or YTD, depending on the run month). */
-- STEP 11C: FORWARD SCORE BASE RATE PARAMETERS
-- No new untested thresholds.
-- Material is used when valid. Product family and manufacturer are only fallback sources.

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_SCORE_PARAMS_v7 AS

WITH universe AS (
    SELECT
        score_run_id,
        score_generation_dt,
        jump_off_month,
        anchor_month,
        forecast_start_month,
        forecast_end_month,
        score_rate_method,
        rate_window_start_month,
        rate_window_end_month,

        mtrl_num,
        ndc_num,
        mtrl_nme_nvgton,

        cust_prod_category,
        manufacturer_id,
        manufacturer_name,

        thera_cls_cd_clean,
        thera_cls_dscr,
        therapeutic_class,

        product_family,
        sell_dscr,
        usa_patent_expiry,

        anchor_month_wac,
        anchor_month_buy_profit,
        anchor_month_ffs,
        anchor_month_vcd,
        anchor_month_rdc,
        anchor_month_other_buyside,
        anchor_observed_month_flag

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_SCORE_UNIVERSE_v7
),

rate_history AS (
    SELECT
        u.score_run_id,

        u.mtrl_num,
        u.ndc_num,
        u.product_family,
        u.manufacturer_id,
        u.manufacturer_name,

        p.month_start_dt,

        COALESCE(p.wac, 0) AS wac,
        COALESCE(p.buy_profit, 0) AS buy_profit,
        COALESCE(p.ffs, 0) AS ffs,
        COALESCE(p.vcd, 0) AS vcd,
        COALESCE(p.rdc, 0) AS rdc,
        COALESCE(p.other_buyside, 0) AS other_buyside

    FROM universe u

    INNER JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_PANEL_v7 p
        ON u.mtrl_num = p.mtrl_num
       AND COALESCE(u.ndc_num, 'UNKNOWN') = COALESCE(p.ndc_num, 'UNKNOWN')
       AND p.month_start_dt >= u.rate_window_start_month
       AND p.month_start_dt <= u.rate_window_end_month

    WHERE COALESCE(p.observed_month_flag, 0) = 1
      AND COALESCE(p.wac, 0) > 0
      AND COALESCE(p.buy_profit, 0) >= 0
      AND COALESCE(p.buy_profit, 0) / NULLIF(COALESCE(p.wac, 0), 0) BETWEEN 0 AND 1
),

material_params AS (
    SELECT
        score_run_id,
        mtrl_num,
        ndc_num,

        COUNT(DISTINCT month_start_dt) AS material_rate_month_cnt,

        SUM(wac) AS material_rate_wac,
        SUM(buy_profit) AS material_rate_buy_profit,
        SUM(ffs) AS material_rate_ffs,
        SUM(vcd) AS material_rate_vcd,
        SUM(rdc) AS material_rate_rdc,
        SUM(other_buyside) AS material_rate_other_buyside,

        SUM(buy_profit) / NULLIF(SUM(wac), 0) AS material_buy_profit_rate,
        SUM(ffs) / NULLIF(SUM(wac), 0) AS material_ffs_rate,
        SUM(vcd) / NULLIF(SUM(wac), 0) AS material_vcd_rate,
        SUM(rdc) / NULLIF(SUM(wac), 0) AS material_rdc_rate,
        SUM(other_buyside) / NULLIF(SUM(wac), 0) AS material_other_buyside_rate

    FROM rate_history

    GROUP BY
        score_run_id,
        mtrl_num,
        ndc_num
),

product_family_params AS (
    SELECT
        score_run_id,
        product_family,
        manufacturer_name,

        COUNT(DISTINCT CONCAT(mtrl_num, '||', COALESCE(ndc_num, 'UNKNOWN'))) AS pf_material_ndc_cnt,

        SUM(wac) AS pf_rate_wac,
        SUM(buy_profit) AS pf_rate_buy_profit,
        SUM(ffs) AS pf_rate_ffs,
        SUM(vcd) AS pf_rate_vcd,
        SUM(rdc) AS pf_rate_rdc,
        SUM(other_buyside) AS pf_rate_other_buyside,

        SUM(buy_profit) / NULLIF(SUM(wac), 0) AS pf_buy_profit_rate,
        SUM(ffs) / NULLIF(SUM(wac), 0) AS pf_ffs_rate,
        SUM(vcd) / NULLIF(SUM(wac), 0) AS pf_vcd_rate,
        SUM(rdc) / NULLIF(SUM(wac), 0) AS pf_rdc_rate,
        SUM(other_buyside) / NULLIF(SUM(wac), 0) AS pf_other_buyside_rate

    FROM rate_history

    WHERE product_family IS NOT NULL
      AND TRIM(product_family) <> ''
      AND UPPER(TRIM(product_family)) <> 'UNKNOWN'
      AND manufacturer_name IS NOT NULL
      AND TRIM(manufacturer_name) <> ''

    GROUP BY
        score_run_id,
        product_family,
        manufacturer_name
),

manufacturer_params AS (
    SELECT
        score_run_id,
        manufacturer_id,

        COUNT(DISTINCT CONCAT(mtrl_num, '||', COALESCE(ndc_num, 'UNKNOWN'))) AS mfr_material_ndc_cnt,

        SUM(wac) AS mfr_rate_wac,
        SUM(buy_profit) AS mfr_rate_buy_profit,
        SUM(ffs) AS mfr_rate_ffs,
        SUM(vcd) AS mfr_rate_vcd,
        SUM(rdc) AS mfr_rate_rdc,
        SUM(other_buyside) AS mfr_rate_other_buyside,

        SUM(buy_profit) / NULLIF(SUM(wac), 0) AS mfr_buy_profit_rate,
        SUM(ffs) / NULLIF(SUM(wac), 0) AS mfr_ffs_rate,
        SUM(vcd) / NULLIF(SUM(wac), 0) AS mfr_vcd_rate,
        SUM(rdc) / NULLIF(SUM(wac), 0) AS mfr_rdc_rate,
        SUM(other_buyside) / NULLIF(SUM(wac), 0) AS mfr_other_buyside_rate

    FROM rate_history

    WHERE manufacturer_id IS NOT NULL
      AND TRIM(CAST(manufacturer_id AS STRING)) <> ''

    GROUP BY
        score_run_id,
        manufacturer_id
),

joined AS (
    SELECT
        u.score_run_id,
        u.score_generation_dt,
        u.jump_off_month,
        u.anchor_month,
        u.forecast_start_month,
        u.forecast_end_month,
        u.score_rate_method,
        u.rate_window_start_month,
        u.rate_window_end_month,

        u.mtrl_num,
        u.ndc_num,
        u.mtrl_nme_nvgton,

        u.cust_prod_category,
        u.manufacturer_id,
        u.manufacturer_name,

        u.thera_cls_cd_clean,
        u.thera_cls_dscr,
        u.therapeutic_class,

        u.product_family,
        u.sell_dscr,
        u.usa_patent_expiry,

        u.anchor_month_wac,
        u.anchor_month_buy_profit,
        u.anchor_month_ffs,
        u.anchor_month_vcd,
        u.anchor_month_rdc,
        u.anchor_month_other_buyside,
        u.anchor_observed_month_flag,

        mp.material_rate_month_cnt,
        mp.material_rate_wac,
        mp.material_rate_buy_profit,
        mp.material_rate_ffs,
        mp.material_rate_vcd,
        mp.material_rate_rdc,
        mp.material_rate_other_buyside,
        mp.material_buy_profit_rate,
        mp.material_ffs_rate,
        mp.material_vcd_rate,
        mp.material_rdc_rate,
        mp.material_other_buyside_rate,

        pf.pf_material_ndc_cnt,
        pf.pf_rate_wac,
        pf.pf_rate_buy_profit,
        pf.pf_rate_ffs,
        pf.pf_rate_vcd,
        pf.pf_rate_rdc,
        pf.pf_rate_other_buyside,
        pf.pf_buy_profit_rate,
        pf.pf_ffs_rate,
        pf.pf_vcd_rate,
        pf.pf_rdc_rate,
        pf.pf_other_buyside_rate,

        mfr.mfr_material_ndc_cnt,
        mfr.mfr_rate_wac,
        mfr.mfr_rate_buy_profit,
        mfr.mfr_rate_ffs,
        mfr.mfr_rate_vcd,
        mfr.mfr_rate_rdc,
        mfr.mfr_rate_other_buyside,
        mfr.mfr_buy_profit_rate,
        mfr.mfr_ffs_rate,
        mfr.mfr_vcd_rate,
        mfr.mfr_rdc_rate,
        mfr.mfr_other_buyside_rate

    FROM universe u

    LEFT JOIN material_params mp
        ON u.score_run_id = mp.score_run_id
       AND u.mtrl_num = mp.mtrl_num
       AND COALESCE(u.ndc_num, 'UNKNOWN') = COALESCE(mp.ndc_num, 'UNKNOWN')

    LEFT JOIN product_family_params pf
        ON u.score_run_id = pf.score_run_id
       AND UPPER(TRIM(u.product_family)) = UPPER(TRIM(pf.product_family))
       AND UPPER(TRIM(u.manufacturer_name)) = UPPER(TRIM(pf.manufacturer_name))

    LEFT JOIN manufacturer_params mfr
        ON u.score_run_id = mfr.score_run_id
       AND CAST(u.manufacturer_id AS STRING) = CAST(mfr.manufacturer_id AS STRING)
)

SELECT
    score_run_id,
    score_generation_dt,
    jump_off_month,
    anchor_month,
    forecast_start_month,
    forecast_end_month,
    score_rate_method,
    rate_window_start_month,
    rate_window_end_month,

    mtrl_num,
    ndc_num,
    mtrl_nme_nvgton,

    cust_prod_category,
    manufacturer_id,
    manufacturer_name,

    thera_cls_cd_clean,
    thera_cls_dscr,
    therapeutic_class,

    product_family,
    sell_dscr,
    usa_patent_expiry,

    anchor_month_wac,
    anchor_month_buy_profit,
    anchor_month_ffs,
    anchor_month_vcd,
    anchor_month_rdc,
    anchor_month_other_buyside,
    anchor_observed_month_flag,

    material_rate_month_cnt,
    material_rate_wac,
    material_rate_buy_profit,
    material_buy_profit_rate,

    pf_material_ndc_cnt,
    pf_rate_wac,
    pf_rate_buy_profit,
    pf_buy_profit_rate,

    mfr_material_ndc_cnt,
    mfr_rate_wac,
    mfr_rate_buy_profit,
    mfr_buy_profit_rate,

    CASE
        WHEN material_rate_wac > 0
         AND material_buy_profit_rate IS NOT NULL
            THEN 'MATERIAL'

        WHEN pf_rate_wac > 0
         AND pf_buy_profit_rate IS NOT NULL
            THEN 'PRODUCT_FAMILY'

        WHEN mfr_rate_wac > 0
         AND mfr_buy_profit_rate IS NOT NULL
            THEN 'MANUFACTURER'

        ELSE 'ZERO_DEFAULT'
    END AS score_parameter_source,

    CASE
        WHEN material_rate_wac > 0
         AND material_buy_profit_rate IS NOT NULL
            THEN 1

        WHEN pf_rate_wac > 0
         AND pf_buy_profit_rate IS NOT NULL
            THEN 2

        WHEN mfr_rate_wac > 0
         AND mfr_buy_profit_rate IS NOT NULL
            THEN 3

        ELSE 99
    END AS score_parameter_source_rank,

    CASE
        WHEN material_rate_wac > 0
         AND material_buy_profit_rate IS NOT NULL
            THEN CONCAT(score_rate_method, '_MATERIAL_RATE')

        WHEN pf_rate_wac > 0
         AND pf_buy_profit_rate IS NOT NULL
            THEN CONCAT(score_rate_method, '_PRODUCT_FAMILY_FALLBACK')

        WHEN mfr_rate_wac > 0
         AND mfr_buy_profit_rate IS NOT NULL
            THEN CONCAT(score_rate_method, '_MANUFACTURER_FALLBACK')

        ELSE 'NO_SIGNAL_ZERO_DEFAULT'
    END AS score_parameter_reason,

    CASE
        WHEN material_rate_wac > 0
         AND material_buy_profit_rate IS NOT NULL
            THEN COALESCE(material_buy_profit_rate, 0)

        WHEN pf_rate_wac > 0
         AND pf_buy_profit_rate IS NOT NULL
            THEN COALESCE(pf_buy_profit_rate, 0)

        WHEN mfr_rate_wac > 0
         AND mfr_buy_profit_rate IS NOT NULL
            THEN COALESCE(mfr_buy_profit_rate, 0)

        ELSE 0
    END AS base_buy_profit_score_rate,

    CASE
        WHEN material_rate_wac > 0
         AND material_ffs_rate IS NOT NULL
            THEN COALESCE(material_ffs_rate, 0)

        WHEN pf_rate_wac > 0
         AND pf_ffs_rate IS NOT NULL
            THEN COALESCE(pf_ffs_rate, 0)

        WHEN mfr_rate_wac > 0
         AND mfr_ffs_rate IS NOT NULL
            THEN COALESCE(mfr_ffs_rate, 0)

        ELSE 0
    END AS base_ffs_score_rate,

    CASE
        WHEN material_rate_wac > 0
         AND material_vcd_rate IS NOT NULL
            THEN COALESCE(material_vcd_rate, 0)

        WHEN pf_rate_wac > 0
         AND pf_vcd_rate IS NOT NULL
            THEN COALESCE(pf_vcd_rate, 0)

        WHEN mfr_rate_wac > 0
         AND mfr_vcd_rate IS NOT NULL
            THEN COALESCE(mfr_vcd_rate, 0)

        ELSE 0
    END AS base_vcd_score_rate,

    CASE
        WHEN material_rate_wac > 0
         AND material_rdc_rate IS NOT NULL
            THEN COALESCE(material_rdc_rate, 0)

        WHEN pf_rate_wac > 0
         AND pf_rdc_rate IS NOT NULL
            THEN COALESCE(pf_rdc_rate, 0)

        WHEN mfr_rate_wac > 0
         AND mfr_rdc_rate IS NOT NULL
            THEN COALESCE(mfr_rdc_rate, 0)

        ELSE 0
    END AS base_rdc_score_rate,

    CASE
        WHEN material_rate_wac > 0
         AND material_other_buyside_rate IS NOT NULL
            THEN COALESCE(material_other_buyside_rate, 0)

        WHEN pf_rate_wac > 0
         AND pf_other_buyside_rate IS NOT NULL
            THEN COALESCE(pf_other_buyside_rate, 0)

        WHEN mfr_rate_wac > 0
         AND mfr_other_buyside_rate IS NOT NULL
            THEN COALESCE(mfr_other_buyside_rate, 0)

        ELSE 0
    END AS base_other_buyside_score_rate

FROM joined;


/* STEP 11D: MATERIAL JAN/FEB SEASONALITY (FORWARD SCORE)
   Computes material-level Jan/Feb seasonal factors for the forward score run.
   Uses the same eligibility thresholds as the backtest (Step 6D), sourced from
   the config table (Steps 11A) rather than hardcoded. Considers all historical
   actuals up through the anchor month, filtering to observed months with
   valid WAC and buy-profit rates. */
-- STEP 11D: MATERIAL JAN/FEB SEASONALITY
-- Reuses the v7-tested seasonality thresholds.

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_MATERIAL_SEASONALITY_v7 AS

WITH cfg AS (
    SELECT
        score_run_id,
        anchor_month,
        min_material_seasonal_month_obs_cnt,
        min_material_seasonal_total_obs_cnt,
        min_material_seasonal_month_wac,
        min_material_seasonal_total_wac,
        min_overall_rate,
        min_seasonal_factor,
        max_seasonal_factor
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_SCORE_CONFIG_v7b
),

universe AS (
    SELECT
        score_run_id,
        anchor_month,
        mtrl_num,
        ndc_num
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_SCORE_UNIVERSE_v7
),

valid_history AS (
    SELECT
        u.score_run_id,
        u.mtrl_num,
        u.ndc_num,

        p.month_start_dt,
        MONTH(p.month_start_dt) AS month_num,

        COALESCE(p.wac, 0) AS wac,
        COALESCE(p.buy_profit, 0) AS buy_profit

    FROM universe u

    INNER JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_PANEL_v7 p
        ON u.mtrl_num = p.mtrl_num
       AND COALESCE(u.ndc_num, 'UNKNOWN') = COALESCE(p.ndc_num, 'UNKNOWN')
       AND p.month_start_dt <= u.anchor_month

    WHERE COALESCE(p.observed_month_flag, 0) = 1
      AND COALESCE(p.wac, 0) >= 100
      AND COALESCE(p.buy_profit, 0) >= 0
      AND COALESCE(p.buy_profit, 0) / NULLIF(COALESCE(p.wac, 0), 0) BETWEEN 0 AND 1
),

month_rollup AS (
    SELECT
        score_run_id,
        mtrl_num,
        ndc_num,
        month_num,

        COUNT(DISTINCT month_start_dt) AS month_obs_cnt,
        SUM(wac) AS month_wac,
        SUM(buy_profit) AS month_buy_profit,

        SUM(buy_profit) / NULLIF(SUM(wac), 0) AS month_buy_profit_rate

    FROM valid_history

    WHERE month_num IN (1, 2)

    GROUP BY
        score_run_id,
        mtrl_num,
        ndc_num,
        month_num
),

overall_rollup AS (
    SELECT
        score_run_id,
        mtrl_num,
        ndc_num,

        COUNT(DISTINCT month_start_dt) AS total_obs_cnt,
        SUM(wac) AS total_wac,
        SUM(buy_profit) AS total_buy_profit,

        SUM(buy_profit) / NULLIF(SUM(wac), 0) AS overall_buy_profit_rate

    FROM valid_history

    GROUP BY
        score_run_id,
        mtrl_num,
        ndc_num
),

joined AS (
    SELECT
        m.score_run_id,
        m.mtrl_num,
        m.ndc_num,
        m.month_num,

        m.month_obs_cnt,
        o.total_obs_cnt,

        m.month_wac,
        o.total_wac,

        m.month_buy_profit,
        o.total_buy_profit,

        m.month_buy_profit_rate,
        o.overall_buy_profit_rate,

        m.month_buy_profit_rate / NULLIF(o.overall_buy_profit_rate, 0) AS raw_material_seasonal_factor

    FROM month_rollup m

    INNER JOIN overall_rollup o
        ON m.score_run_id = o.score_run_id
       AND m.mtrl_num = o.mtrl_num
       AND COALESCE(m.ndc_num, 'UNKNOWN') = COALESCE(o.ndc_num, 'UNKNOWN')
)

SELECT
    j.score_run_id,
    j.mtrl_num,
    j.ndc_num,
    j.month_num,

    j.month_obs_cnt,
    j.total_obs_cnt,

    j.month_wac,
    j.total_wac,

    j.month_buy_profit,
    j.total_buy_profit,

    j.month_buy_profit_rate,
    j.overall_buy_profit_rate,

    j.raw_material_seasonal_factor,

    CASE
        WHEN j.month_obs_cnt >= cfg.min_material_seasonal_month_obs_cnt
         AND j.total_obs_cnt >= cfg.min_material_seasonal_total_obs_cnt
         AND j.month_wac >= cfg.min_material_seasonal_month_wac
         AND j.total_wac >= cfg.min_material_seasonal_total_wac
         AND j.overall_buy_profit_rate >= cfg.min_overall_rate
         AND j.raw_material_seasonal_factor IS NOT NULL
        THEN LEAST(
                cfg.max_seasonal_factor,
                GREATEST(cfg.min_seasonal_factor, j.raw_material_seasonal_factor)
             )
        ELSE 1.0
    END AS material_seasonal_factor,

    CASE
        WHEN j.month_obs_cnt >= cfg.min_material_seasonal_month_obs_cnt
         AND j.total_obs_cnt >= cfg.min_material_seasonal_total_obs_cnt
         AND j.month_wac >= cfg.min_material_seasonal_month_wac
         AND j.total_wac >= cfg.min_material_seasonal_total_wac
         AND j.overall_buy_profit_rate >= cfg.min_overall_rate
         AND j.raw_material_seasonal_factor IS NOT NULL
        THEN 1
        ELSE 0
    END AS material_seasonality_eligible_flag

FROM joined j

INNER JOIN cfg
    ON j.score_run_id = cfg.score_run_id;


/* STEP 11E: PRODUCT-FAMILY JAN/FEB SEASONALITY (FORWARD SCORE)
   Computes product-family + manufacturer Jan/Feb seasonal factors for the
   forward score run. Mirrors the backtest Step 6E logic. Applied when
   material-level seasonality (Step 11D) is ineligible. Thresholds sourced
   from the config table. */
-- STEP 11E: PRODUCT-FAMILY JAN/FEB SEASONALITY
-- Reuses the v7-tested product-family seasonality thresholds.

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_PRODUCT_FAMILY_SEASONALITY_v7 AS

WITH cfg AS (
    SELECT
        score_run_id,
        anchor_month,
        min_family_seasonal_month_obs_cnt,
        min_family_seasonal_total_obs_cnt,
        min_family_seasonal_month_wac,
        min_family_seasonal_total_wac,
        min_overall_rate,
        min_seasonal_factor,
        max_seasonal_factor
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_SCORE_CONFIG_v7b
),

universe AS (
    SELECT
        score_run_id,
        anchor_month,
        mtrl_num,
        ndc_num,
        product_family,
        manufacturer_name
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_SCORE_UNIVERSE_v7
),

valid_history AS (
    SELECT
        u.score_run_id,
        u.product_family,
        u.manufacturer_name,

        p.month_start_dt,
        MONTH(p.month_start_dt) AS month_num,

        COALESCE(p.wac, 0) AS wac,
        COALESCE(p.buy_profit, 0) AS buy_profit

    FROM universe u

    INNER JOIN uspd_analytics_den.analytics_gold.BUYSIDE_BT_MONTHLY_PANEL_v7 p
        ON u.mtrl_num = p.mtrl_num
       AND COALESCE(u.ndc_num, 'UNKNOWN') = COALESCE(p.ndc_num, 'UNKNOWN')
       AND p.month_start_dt <= u.anchor_month

    WHERE COALESCE(p.observed_month_flag, 0) = 1
      AND COALESCE(p.wac, 0) >= 100
      AND COALESCE(p.buy_profit, 0) >= 0
      AND COALESCE(p.buy_profit, 0) / NULLIF(COALESCE(p.wac, 0), 0) BETWEEN 0 AND 1
      AND u.product_family IS NOT NULL
      AND TRIM(u.product_family) <> ''
      AND UPPER(TRIM(u.product_family)) <> 'UNKNOWN'
      AND u.manufacturer_name IS NOT NULL
      AND TRIM(u.manufacturer_name) <> ''
),

month_rollup AS (
    SELECT
        score_run_id,
        product_family,
        manufacturer_name,
        month_num,

        COUNT(DISTINCT month_start_dt) AS month_obs_cnt,
        SUM(wac) AS month_wac,
        SUM(buy_profit) AS month_buy_profit,

        SUM(buy_profit) / NULLIF(SUM(wac), 0) AS month_buy_profit_rate

    FROM valid_history

    WHERE month_num IN (1, 2)

    GROUP BY
        score_run_id,
        product_family,
        manufacturer_name,
        month_num
),

overall_rollup AS (
    SELECT
        score_run_id,
        product_family,
        manufacturer_name,

        COUNT(DISTINCT month_start_dt) AS total_obs_cnt,
        SUM(wac) AS total_wac,
        SUM(buy_profit) AS total_buy_profit,

        SUM(buy_profit) / NULLIF(SUM(wac), 0) AS overall_buy_profit_rate

    FROM valid_history

    GROUP BY
        score_run_id,
        product_family,
        manufacturer_name
),

joined AS (
    SELECT
        m.score_run_id,
        m.product_family,
        m.manufacturer_name,
        m.month_num,

        m.month_obs_cnt,
        o.total_obs_cnt,

        m.month_wac,
        o.total_wac,

        m.month_buy_profit,
        o.total_buy_profit,

        m.month_buy_profit_rate,
        o.overall_buy_profit_rate,

        m.month_buy_profit_rate / NULLIF(o.overall_buy_profit_rate, 0) AS raw_product_family_seasonal_factor

    FROM month_rollup m

    INNER JOIN overall_rollup o
        ON m.score_run_id = o.score_run_id
       AND UPPER(TRIM(m.product_family)) = UPPER(TRIM(o.product_family))
       AND UPPER(TRIM(m.manufacturer_name)) = UPPER(TRIM(o.manufacturer_name))
)

SELECT
    j.score_run_id,
    j.product_family,
    j.manufacturer_name,
    j.month_num,

    j.month_obs_cnt,
    j.total_obs_cnt,

    j.month_wac,
    j.total_wac,

    j.month_buy_profit,
    j.total_buy_profit,

    j.month_buy_profit_rate,
    j.overall_buy_profit_rate,

    j.raw_product_family_seasonal_factor,

    CASE
        WHEN j.month_obs_cnt >= cfg.min_family_seasonal_month_obs_cnt
         AND j.total_obs_cnt >= cfg.min_family_seasonal_total_obs_cnt
         AND j.month_wac >= cfg.min_family_seasonal_month_wac
         AND j.total_wac >= cfg.min_family_seasonal_total_wac
         AND j.overall_buy_profit_rate >= cfg.min_overall_rate
         AND j.raw_product_family_seasonal_factor IS NOT NULL
        THEN LEAST(
                cfg.max_seasonal_factor,
                GREATEST(cfg.min_seasonal_factor, j.raw_product_family_seasonal_factor)
             )
        ELSE 1.0
    END AS product_family_seasonal_factor,

    CASE
        WHEN j.month_obs_cnt >= cfg.min_family_seasonal_month_obs_cnt
         AND j.total_obs_cnt >= cfg.min_family_seasonal_total_obs_cnt
         AND j.month_wac >= cfg.min_family_seasonal_month_wac
         AND j.total_wac >= cfg.min_family_seasonal_total_wac
         AND j.overall_buy_profit_rate >= cfg.min_overall_rate
         AND j.raw_product_family_seasonal_factor IS NOT NULL
        THEN 1
        ELSE 0
    END AS product_family_seasonality_eligible_flag

FROM joined j

INNER JOIN cfg
    ON j.score_run_id = cfg.score_run_id;


-- select * from uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_MONTH_TEMPLATE_v7 

/* STEP 11F: FORWARD MONTH TEMPLATE
   Generates the complete list of 60 monthly forecast periods for the forward
   score run, using POSEXPLODE on a SEQUENCE. Each row includes the forecast
   month date, its sequential position (1-60), the McKesson fiscal year label
   (April–March convention), the calendar month number, and the calendar year.
   This template is cross-joined with the params in Step 11G to produce one
   row per material per forecast month. */
-- STEP 11F: FORWARD MONTH TEMPLATE
-- Generates 60 monthly forecast score periods.

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_MONTH_TEMPLATE_v7 AS

WITH cfg AS (
    SELECT
        score_run_id,
        forecast_start_month,
        forecast_end_month
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_SCORE_CONFIG_v7b
),

months AS (
    SELECT
        cfg.score_run_id,
        exploded_months.month_pos,
        exploded_months.forecast_month
    FROM cfg
    LATERAL VIEW POSEXPLODE(
        SEQUENCE(
            cfg.forecast_start_month,
            cfg.forecast_end_month,
            INTERVAL 1 MONTH
        )
    ) exploded_months AS month_pos, forecast_month
)

SELECT
    score_run_id,
    TO_DATE(forecast_month) AS forecast_month,
    month_pos + 1 AS forecast_horizon_month_num,

    CASE
        WHEN MONTH(TO_DATE(forecast_month)) >= 4
            THEN CONCAT('FY', CAST(YEAR(TO_DATE(forecast_month)) + 1 AS STRING))
        ELSE CONCAT('FY', CAST(YEAR(TO_DATE(forecast_month)) AS STRING))
    END AS fiscal_year_label,

    MONTH(TO_DATE(forecast_month)) AS forecast_month_num,
    YEAR(TO_DATE(forecast_month)) AS forecast_calendar_year

FROM months;


--select * from uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_BUYSIDE_SCORE_v7 order by mtrl_num, anchor_month, forecast_month;

-- select distinct mtrl_num, jump_off_month,forecast_month from uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_BUYSIDE_SCORE_v7 order by mtrl_num, jump_off_month, forecast_month;

-- select distinct mtrl_num, jump_off_month from uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_BUYSIDE_SCORE_v7 order by mtrl_num, jump_off_month;


/* STEP 11G: FINAL FORWARD BUYSIDE SCORE TABLE
   The production output table. Produces one row per material/NDC/forecast month
   for the next 60 months. Joins the rate params (Step 11C), month template
   (Step 11F), and seasonality tables (Steps 11D, 11E) to compute the final
   seasonality-adjusted buy-profit score rate and dollarized score amounts.

   Key outputs:
     final_buy_profit_score_rate — Base rate adjusted for Jan/Feb seasonality
                                   (material-level if eligible, else product-family)
     final_buy_profit_score_dollars — final_rate × anchor_month_wac
                                      (uses anchor WAC as the WAC basis since
                                       no future WAC forecast is available)
     seasonality_source / seasonality_applied_flag — Which level of seasonal
                                      adjustment was applied (if any)
   Note: Unlike the backtest (which uses actual future WAC for dollarization),
   the forward score uses the anchor month WAC as a proxy for future WAC.
   This means dollar forecasts are "rate × last known WAC" rather than
   "rate × actual future WAC." */
-- STEP 11G: FINAL FORWARD BUYSIDE SCORE TABLE
-- One row per material/NDC/month for the next 60 months.

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_BUYSIDE_SCORE_v7 AS

WITH params AS (
    SELECT
        score_run_id,
        score_generation_dt,
        jump_off_month,
        anchor_month,
        forecast_start_month,
        forecast_end_month,
        score_rate_method,
        rate_window_start_month,
        rate_window_end_month,

        mtrl_num,
        ndc_num,
        mtrl_nme_nvgton,

        cust_prod_category,
        manufacturer_id,
        manufacturer_name,

        thera_cls_cd_clean,
        thera_cls_dscr,
        therapeutic_class,

        product_family,
        sell_dscr,
        usa_patent_expiry,

        anchor_month_wac,
        anchor_month_buy_profit,
        anchor_month_ffs,
        anchor_month_vcd,
        anchor_month_rdc,
        anchor_month_other_buyside,
        anchor_observed_month_flag,

        material_rate_month_cnt,
        material_rate_wac,
        material_buy_profit_rate,

        pf_material_ndc_cnt,
        pf_rate_wac,
        pf_buy_profit_rate,

        mfr_material_ndc_cnt,
        mfr_rate_wac,
        mfr_buy_profit_rate,

        score_parameter_source,
        score_parameter_source_rank,
        score_parameter_reason,

        base_buy_profit_score_rate,
        base_ffs_score_rate,
        base_vcd_score_rate,
        base_rdc_score_rate,
        base_other_buyside_score_rate

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_SCORE_PARAMS_v7
),

months AS (
    SELECT
        score_run_id,
        forecast_month,
        forecast_horizon_month_num,
        fiscal_year_label,
        forecast_month_num,
        forecast_calendar_year
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_MONTH_TEMPLATE_v7
),

material_seasonality AS (
    SELECT
        score_run_id,
        mtrl_num,
        ndc_num,
        month_num,
        material_seasonal_factor,
        material_seasonality_eligible_flag
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_MATERIAL_SEASONALITY_v7
),

product_family_seasonality AS (
    SELECT
        score_run_id,
        product_family,
        manufacturer_name,
        month_num,
        product_family_seasonal_factor,
        product_family_seasonality_eligible_flag
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_PRODUCT_FAMILY_SEASONALITY_v7
),

joined AS (
    SELECT
        p.score_run_id,
        p.score_generation_dt,
        p.jump_off_month,
        p.anchor_month,
        p.forecast_start_month,
        p.forecast_end_month,

        p.score_rate_method,
        p.rate_window_start_month,
        p.rate_window_end_month,

        m.forecast_month,
        m.forecast_horizon_month_num,
        m.fiscal_year_label,
        m.forecast_month_num,
        m.forecast_calendar_year,

        p.mtrl_num,
        p.ndc_num,
        p.mtrl_nme_nvgton,

        p.cust_prod_category,
        p.manufacturer_id,
        p.manufacturer_name,

        p.thera_cls_cd_clean,
        p.thera_cls_dscr,
        p.therapeutic_class,

        p.product_family,
        p.sell_dscr,
        p.usa_patent_expiry,

        p.anchor_month_wac,
        p.anchor_month_buy_profit,
        p.anchor_month_ffs,
        p.anchor_month_vcd,
        p.anchor_month_rdc,
        p.anchor_month_other_buyside,
        p.anchor_observed_month_flag,

        p.material_rate_month_cnt,
        p.material_rate_wac,
        p.material_buy_profit_rate,

        p.pf_material_ndc_cnt,
        p.pf_rate_wac,
        p.pf_buy_profit_rate,

        p.mfr_material_ndc_cnt,
        p.mfr_rate_wac,
        p.mfr_buy_profit_rate,

        p.score_parameter_source,
        p.score_parameter_source_rank,
        p.score_parameter_reason,

        p.base_buy_profit_score_rate,
        p.base_ffs_score_rate,
        p.base_vcd_score_rate,
        p.base_rdc_score_rate,
        p.base_other_buyside_score_rate,

        COALESCE(ms.material_seasonal_factor, 1.0) AS material_seasonal_factor,
        COALESCE(ms.material_seasonality_eligible_flag, 0) AS material_seasonality_eligible_flag,

        COALESCE(pfs.product_family_seasonal_factor, 1.0) AS product_family_seasonal_factor,
        COALESCE(pfs.product_family_seasonality_eligible_flag, 0) AS product_family_seasonality_eligible_flag

    FROM params p

    INNER JOIN months m
        ON p.score_run_id = m.score_run_id

    LEFT JOIN material_seasonality ms
        ON p.score_run_id = ms.score_run_id
       AND p.mtrl_num = ms.mtrl_num
       AND COALESCE(p.ndc_num, 'UNKNOWN') = COALESCE(ms.ndc_num, 'UNKNOWN')
       AND m.forecast_month_num = ms.month_num

    LEFT JOIN product_family_seasonality pfs
        ON p.score_run_id = pfs.score_run_id
       AND UPPER(TRIM(p.product_family)) = UPPER(TRIM(pfs.product_family))
       AND UPPER(TRIM(p.manufacturer_name)) = UPPER(TRIM(pfs.manufacturer_name))
       AND m.forecast_month_num = pfs.month_num
)

SELECT
    score_run_id,
    score_generation_dt,
    jump_off_month,
    anchor_month,
    forecast_start_month,
    forecast_end_month,

    score_rate_method,
    rate_window_start_month,
    rate_window_end_month,

    forecast_month,
    forecast_horizon_month_num,
    fiscal_year_label,
    forecast_month_num,
    forecast_calendar_year,

    mtrl_num,
    ndc_num,
    mtrl_nme_nvgton,

    cust_prod_category,
    manufacturer_id,
    manufacturer_name,

    thera_cls_cd_clean,
    thera_cls_dscr,
    therapeutic_class,

    product_family,
    sell_dscr,
    usa_patent_expiry,

    score_parameter_source,
    score_parameter_source_rank,
    score_parameter_reason,

    material_rate_month_cnt,
    material_rate_wac,
    material_buy_profit_rate,

    pf_material_ndc_cnt,
    pf_rate_wac,
    pf_buy_profit_rate,

    mfr_material_ndc_cnt,
    mfr_rate_wac,
    mfr_buy_profit_rate,

    base_buy_profit_score_rate,
    base_ffs_score_rate,
    base_vcd_score_rate,
    base_rdc_score_rate,
    base_other_buyside_score_rate,

    material_seasonal_factor,
    material_seasonality_eligible_flag,
    product_family_seasonal_factor,
    product_family_seasonality_eligible_flag,

    CASE
        WHEN forecast_month_num IN (1, 2)
         AND material_seasonality_eligible_flag = 1
            THEN 'MATERIAL_JAN_FEB'

        WHEN forecast_month_num IN (1, 2)
         AND product_family_seasonality_eligible_flag = 1
            THEN 'PRODUCT_FAMILY_JAN_FEB'

        ELSE 'NO_SEASONALITY'
    END AS seasonality_source,

    CASE
        WHEN forecast_month_num IN (1, 2)
         AND material_seasonality_eligible_flag = 1
            THEN material_seasonal_factor

        WHEN forecast_month_num IN (1, 2)
         AND product_family_seasonality_eligible_flag = 1
            THEN product_family_seasonal_factor

        ELSE 1.0
    END AS selected_seasonal_factor,

    CASE
        WHEN forecast_month_num IN (1, 2)
         AND (
                material_seasonality_eligible_flag = 1
             OR product_family_seasonality_eligible_flag = 1
             )
            THEN 1
        ELSE 0
    END AS seasonality_applied_flag,

    LEAST(
        1.0,
        GREATEST(
            0.0,
            base_buy_profit_score_rate
            *
            CASE
                WHEN forecast_month_num IN (1, 2)
                 AND material_seasonality_eligible_flag = 1
                    THEN material_seasonal_factor

                WHEN forecast_month_num IN (1, 2)
                 AND product_family_seasonality_eligible_flag = 1
                    THEN product_family_seasonal_factor

                ELSE 1.0
            END
        )
    ) AS projected_buy_profit_score_rate,

    base_ffs_score_rate AS projected_ffs_score_rate,
    base_vcd_score_rate AS projected_vcd_score_rate,
    base_rdc_score_rate AS projected_rdc_score_rate,
    base_other_buyside_score_rate AS projected_other_buyside_score_rate,

    CURRENT_TIMESTAMP() AS created_ts

FROM joined;


select * from uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_BUYSIDE_SCORE_v7 order by  mtrl_num, jump_off_month, forecast_month limit 1000;

select mtrl_num, jump_off_month, forecast_month from uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_BUYSIDE_SCORE_v7 order by  mtrl_num, jump_off_month, forecast_month limit 1000

--Buyside table to Jon v2
CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_FORECASTS_08112026_v1 AS

SELECT DISTINCT
    /* ======================================================
       LOAD METADATA
       ====================================================== */

    CURRENT_TIMESTAMP()                                        AS load_ts,

    CAST(CURRENT_TIMESTAMP() AS DATE)                          AS load_date,

    DATE_FORMAT(CURRENT_TIMESTAMP(),'HH:mm')                   AS load_time,

    DATE_FORMAT(CURRENT_TIMESTAMP(),'yyyy-MM')                 AS load_year_month,

    /* ======================================================
       FORECAST ORIGIN
       ====================================================== */

    DATE_FORMAT(jump_off_month,'yyyy-MM')                      AS fcst_origin_year_month,

    /* ======================================================
       FORECAST YEAR NUMBER
       ====================================================== */

    FLOOR(
        MONTHS_BETWEEN(
            forecast_month,
            jump_off_month
        ) / 12
    )                                                          AS forecast_year_num,

    /* ======================================================
       CALENDAR MONTH
       ====================================================== */

    DATE_FORMAT(forecast_month,'yyyy-MM')                      AS forecast_cal_year_month,

    /* ======================================================
       FISCAL MONTH
       McKesson:
       Apr=P01
       ...
       Mar=P12
       ====================================================== */

    CONCAT(
        CASE
            WHEN MONTH(forecast_month) >= 4
            THEN YEAR(forecast_month) + 1
            ELSE YEAR(forecast_month)
        END,
        '-',
        LPAD(
            CASE
                WHEN MONTH(forecast_month) >= 4
                THEN MONTH(forecast_month) - 3
                ELSE MONTH(forecast_month) + 9
            END,
            2,
            '0'
        )
    ) AS forecast_fiscal_year_month,



    mtrl_num,
    ndc_num,
    projected_buy_profit_score_rate AS buyside_rate_forecast

FROM uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_BUYSIDE_SCORE_v7

ORDER BY
    fcst_origin_year_month,
    mtrl_num,
    forecast_cal_year_month;


select * from uspd_analytics_den.analytics_gold.BUYSIDE_FORWARD_BUYSIDE_SCORE_v1;

select * from uspd_analytics_den.analytics_gold.BUYSIDE_FORECASTS_08112026_v1 ORDER BY
    mtrl_num,
    fcst_origin_year_month,
    forecast_cal_year_month;

select * from uspd_analytics_den.analytics_gold.BUYSIDE_FORECASTS_07272026_v1
where buyside_rate_forecast is null;

--Table for UAT:
-- select * from uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7;

-- select count(distinct mtrl_num) from uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7;
--33,744


-----------------------------------------------------------------------------------------------------------------
-----------------------------------------------------------------------------------------------------------------

-- QC Goals:

-- 1. Portfolio/monthly level:
--    Monthly total buy profit should look reasonable.
--    Forecast trend should not systematically over- or under-forecast.

-- 2. Product level:
--    Top 100 products should hit at least 90% pass rate.
--    Rest products should hit at least 80% pass rate.




-- QC 1: Monthly portfolio trend QC

CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_MONTHLY_PORTFOLIO_QC_v7 AS

SELECT
   run_id,
    eval_scope,
    forecast_month,

    CASE
        WHEN MONTH(forecast_month) >= 4
        THEN CONCAT('FY', CAST(YEAR(forecast_month) + 1 AS STRING))
        ELSE CONCAT('FY', CAST(YEAR(forecast_month) AS STRING))
    END AS fiscal_year_label,

    COUNT(*) AS row_cnt,
    COUNT(DISTINCT CONCAT(mtrl_num, '||', COALESCE(ndc_num, 'UNKNOWN'))) AS material_ndc_cnt,

    SUM(actual_monthly_wac) AS actual_wac,

    SUM(actual_monthly_buy_profit) AS actual_buy_profit,
    SUM(forecast_monthly_buy_profit) AS forecast_buy_profit,

    SUM(forecast_monthly_buy_profit) - SUM(actual_monthly_buy_profit) AS dollar_variance,

    CASE
        WHEN SUM(actual_monthly_buy_profit) <> 0
        THEN (
            SUM(forecast_monthly_buy_profit) - SUM(actual_monthly_buy_profit)
        ) / ABS(SUM(actual_monthly_buy_profit))
    END AS variance_pct

FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7

WHERE 
include_in_final_uat_flag = 1
  AND anchor_history_bucket IN ('6_11_MONTHS', '12_PLUS_MONTHS')
  AND 
  eval_scope = 'EXCL_WAC_DECREASE'

GROUP BY
    run_id,
    eval_scope,
    forecast_month,
    CASE
        WHEN MONTH(forecast_month) >= 4
        THEN CONCAT('FY', CAST(YEAR(forecast_month) + 1 AS STRING))
        ELSE CONCAT('FY', CAST(YEAR(forecast_month) AS STRING))
    END;

--select * from uspd_analytics_den.analytics_gold.BUYSIDE_MONTHLY_PORTFOLIO_QC_v7;



--Review QC1
--DEMO-1a
/* QC: Portfolio-level monthly forecast vs. actual for BT_2025_01 / EXCL_WAC_DECREASE.
   Reads from the pre-aggregated monthly portfolio QC table. One row per forecast month.
   Useful for spotting months where the model is systematically over- or under-forecasting.
   variance_pct = (forecast - actual) / |actual|; positive = over-forecast. */
SELECT
    run_id,
   eval_scope,
    forecast_month,
   fiscal_year_label,

    actual_buy_profit,
    forecast_buy_profit,
   dollar_variance,
    ROUND(100.0 * variance_pct, 2) AS variance_pct

FROM uspd_analytics_den.analytics_gold.BUYSIDE_MONTHLY_PORTFOLIO_QC_v6
WHERE run_id = 'BT_2025_01' and eval_scope = 'EXCL_WAC_DECREASE'
ORDER BY
    run_id,
    eval_scope,
    forecast_month;


--Review QC2
/* QC: Rebuild the monthly portfolio QC table for ALL_ROWS scope using v7 eval detail.
   Aggregates the eval detail table to one row per run / eval_scope / forecast month.
   ALL_ROWS includes the full portfolio (no WAC decrease or negative buy-profit exclusions),
   so this gives a broader picture than the official UAT view.
   Commented-out WHERE filters (include_in_final_uat_flag, anchor_history_bucket) can be
   activated to narrow the scope for targeted QC without touching the source table. */
CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_MONTHLY_PORTFOLIO_QC_v7b AS

SELECT
   run_id,
    eval_scope,
    forecast_month,

    CASE
        WHEN MONTH(forecast_month) >= 4
        THEN CONCAT('FY', CAST(YEAR(forecast_month) + 1 AS STRING))
        ELSE CONCAT('FY', CAST(YEAR(forecast_month) AS STRING))
    END AS fiscal_year_label,

    COUNT(*) AS row_cnt,
    COUNT(DISTINCT CONCAT(mtrl_num, '||', COALESCE(ndc_num, 'UNKNOWN'))) AS material_ndc_cnt,

    SUM(actual_monthly_wac) AS actual_wac,

    SUM(actual_monthly_buy_profit) AS actual_buy_profit,
    SUM(forecast_monthly_buy_profit) AS forecast_buy_profit,

    SUM(forecast_monthly_buy_profit) - SUM(actual_monthly_buy_profit) AS dollar_variance,

    CASE
        WHEN SUM(actual_monthly_buy_profit) <> 0
        THEN (
            SUM(forecast_monthly_buy_profit) - SUM(actual_monthly_buy_profit)
        ) / ABS(SUM(actual_monthly_buy_profit))
    END AS variance_pct

FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7

WHERE 
  eval_scope = 'ALL_ROWS'
-- include_in_final_uat_flag = 1
--   AND anchor_history_bucket IN ('6_11_MONTHS', '12_PLUS_MONTHS')

GROUP BY
    run_id,
    eval_scope,
    forecast_month,
    CASE
        WHEN MONTH(forecast_month) >= 4
        THEN CONCAT('FY', CAST(YEAR(forecast_month) + 1 AS STRING))
        ELSE CONCAT('FY', CAST(YEAR(forecast_month) AS STRING))
    END;



--DEMO-1b
/* QC: Portfolio-level monthly forecast vs. actual for BT_2025_01 / ALL_ROWS.
   Same structure as DEMO-1a but reads from the newly built v7b QC table against
   the full portfolio scope. Use alongside DEMO-1a to see how WAC decrease and
   negative buy-profit products move the aggregate variance. */
SELECT
    run_id,
   eval_scope,
    forecast_month,
   fiscal_year_label,

    actual_buy_profit,
    forecast_buy_profit,
   dollar_variance,
    ROUND(100.0 * variance_pct, 2) AS variance_pct

FROM uspd_analytics_den.analytics_gold.BUYSIDE_MONTHLY_PORTFOLIO_QC_v7b
WHERE run_id = 'BT_2025_01' and eval_scope = 'ALL_ROWS'
ORDER BY
    run_id,
    eval_scope,
    forecast_month;


--Demo 1c
/* QC: Side-by-side comparison of Official UAT vs. Full Portfolio aggregate totals.
   Quantifies the dollar and product-count impact of moving from the full portfolio
   to the UAT-scoped view (~$13.9B vs ~$18.5B actuals per the demo card).
   Official UAT applies three filters on top of ALL_ROWS:
     1. eval_scope = EXCL_WAC_DECREASE (removes WAC decrease and negative buy-profit materials)
     2. include_in_final_uat_flag = 1
     3. anchor_history_bucket IN ('6_11_MONTHS', '12_PLUS_MONTHS') — sufficient rate history
   Results are ordered so Official UAT appears first for easy comparison. */
-- Product counts tied to the demo card totals: ~$13.9B vs ~$18.5B

WITH official_uat AS (

    SELECT
        'Official UAT' AS dashboard_view,
        run_id,

        COUNT(*) AS row_cnt,
        COUNT(DISTINCT CONCAT(mtrl_num, '||', COALESCE(ndc_num, 'UNKNOWN'))) AS material_ndc_cnt,

        SUM(COALESCE(actual_monthly_wac, 0.0)) AS actual_wac,
        SUM(COALESCE(actual_monthly_buy_profit, 0.0)) AS actual_buy_profit,
        SUM(COALESCE(forecast_monthly_buy_profit, 0.0)) AS forecast_buy_profit,

        SUM(COALESCE(forecast_monthly_buy_profit, 0.0))
            - SUM(COALESCE(actual_monthly_buy_profit, 0.0)) AS dollar_variance,

        CASE
            WHEN SUM(COALESCE(actual_monthly_buy_profit, 0.0)) <> 0
            THEN (
                SUM(COALESCE(forecast_monthly_buy_profit, 0.0))
                - SUM(COALESCE(actual_monthly_buy_profit, 0.0))
            ) / ABS(SUM(COALESCE(actual_monthly_buy_profit, 0.0)))
        END AS variance_pct

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7

    WHERE run_id = 'BT_2025_01'
      AND eval_scope = 'EXCL_WAC_DECREASE'
      AND include_in_final_uat_flag = 1
      AND anchor_history_bucket IN ('6_11_MONTHS', '12_PLUS_MONTHS')

    GROUP BY
        run_id
),

full_portfolio AS (

    SELECT
        'Full Portfolio' AS dashboard_view,
        run_id,

        COUNT(*) AS row_cnt,
        COUNT(DISTINCT CONCAT(mtrl_num, '||', COALESCE(ndc_num, 'UNKNOWN'))) AS material_ndc_cnt,

        SUM(COALESCE(actual_monthly_wac, 0.0)) AS actual_wac,
        SUM(COALESCE(actual_monthly_buy_profit, 0.0)) AS actual_buy_profit,
        SUM(COALESCE(forecast_monthly_buy_profit, 0.0)) AS forecast_buy_profit,

        SUM(COALESCE(forecast_monthly_buy_profit, 0.0))
            - SUM(COALESCE(actual_monthly_buy_profit, 0.0)) AS dollar_variance,

        CASE
            WHEN SUM(COALESCE(actual_monthly_buy_profit, 0.0)) <> 0
            THEN (
                SUM(COALESCE(forecast_monthly_buy_profit, 0.0))
                - SUM(COALESCE(actual_monthly_buy_profit, 0.0))
            ) / ABS(SUM(COALESCE(actual_monthly_buy_profit, 0.0)))
        END AS variance_pct

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7

    WHERE run_id = 'BT_2025_01'
      AND eval_scope = 'ALL_ROWS'

    GROUP BY
        run_id
)

SELECT
    dashboard_view,
    run_id,
    row_cnt,
    material_ndc_cnt,
    actual_wac,
    actual_buy_profit,
    forecast_buy_profit,
    dollar_variance,
    ROUND(100.0 * variance_pct, 2) AS variance_pct

FROM official_uat

UNION ALL

SELECT
    dashboard_view,
    run_id,
    row_cnt,
    material_ndc_cnt,
    actual_wac,
    actual_buy_profit,
    forecast_buy_profit,
    dollar_variance,
    ROUND(100.0 * variance_pct, 2) AS variance_pct

FROM full_portfolio

ORDER BY
    CASE
        WHEN dashboard_view = 'Official UAT' THEN 1
        WHEN dashboard_view = 'Full Portfolio' THEN 2
        ELSE 99
    END
;


--Demo 1d:
/* QC: Material/NDC-level bridge explaining the drop from Full Portfolio to Official UAT.
   Classifies every material/NDC in ALL_ROWS into one of six mutually exclusive buckets
   based on which exclusion rule removes it from the official UAT view:
     01 — Included in current Official UAT (passes all filters)
     02 — Excluded: has both WAC decrease and negative buy-profit history
     03 — Excluded: WAC decrease only
     04 — Excluded: negative buy-profit history only
     05 — Excluded: insufficient anchor history (< 6 observed months pre-jump-off)
     06 — Excluded: other include_in_final_uat_flag rule
   Each bucket is summarized with product count, WAC, actual buy-profit, and forecast
   buy-profit, expressed both as raw dollars and as a share of the full portfolio total.
   Use this to quantify exactly how much volume each exclusion category removes. */
-- Breakdown of material/NDCs causing the drop from Full Portfolio to current Official UAT dashboard view

WITH full_portfolio AS (

    SELECT
        run_id,
        mtrl_num,
        ndc_num,

        SUM(COALESCE(actual_monthly_wac, 0.0)) AS full_actual_wac,
        SUM(COALESCE(actual_monthly_buy_profit, 0.0)) AS full_actual_buy_profit,
        SUM(COALESCE(forecast_monthly_buy_profit, 0.0)) AS full_forecast_buy_profit

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7

    WHERE run_id = 'BT_2025_01'
      AND eval_scope = 'ALL_ROWS'

    GROUP BY
        run_id,
        mtrl_num,
        ndc_num
),

official_scope_attributes AS (

    SELECT
        run_id,
        mtrl_num,
        ndc_num,

        MAX(COALESCE(historical_wac_decrease_flag, 0)) AS historical_wac_decrease_flag,
        MAX(COALESCE(has_negative_buy_profit_history_flag, 0)) AS has_negative_buy_profit_history_flag,

        MAX(CASE
            WHEN anchor_history_bucket IN ('6_11_MONTHS', '12_PLUS_MONTHS')
                THEN 1
            ELSE 0
        END) AS sufficient_anchor_history_flag,

        MAX(COALESCE(include_in_final_uat_flag, 0)) AS include_in_final_uat_flag

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7

    WHERE run_id = 'BT_2025_01'
      AND eval_scope = 'EXCL_WAC_DECREASE'

    GROUP BY
        run_id,
        mtrl_num,
        ndc_num
),

classified AS (

    SELECT
        fp.run_id,
        fp.mtrl_num,
        fp.ndc_num,

        fp.full_actual_wac,
        fp.full_actual_buy_profit,
        fp.full_forecast_buy_profit,

        COALESCE(a.historical_wac_decrease_flag, 0) AS historical_wac_decrease_flag,
        COALESCE(a.has_negative_buy_profit_history_flag, 0) AS has_negative_buy_profit_history_flag,
        COALESCE(a.sufficient_anchor_history_flag, 0) AS sufficient_anchor_history_flag,
        COALESCE(a.include_in_final_uat_flag, 0) AS include_in_final_uat_flag,

        CASE
            WHEN COALESCE(a.historical_wac_decrease_flag, 0) = 0
             AND COALESCE(a.has_negative_buy_profit_history_flag, 0) = 0
             AND COALESCE(a.sufficient_anchor_history_flag, 0) = 1
             AND COALESCE(a.include_in_final_uat_flag, 0) = 1
                THEN '01_INCLUDED_IN_CURRENT_OFFICIAL_UAT'

            WHEN COALESCE(a.historical_wac_decrease_flag, 0) = 1
             AND COALESCE(a.has_negative_buy_profit_history_flag, 0) = 1
                THEN '02_EXCLUDED_WAC_DECREASE_AND_NEGATIVE_BUY_PROFIT'

            WHEN COALESCE(a.historical_wac_decrease_flag, 0) = 1
                THEN '03_EXCLUDED_WAC_DECREASE'

            WHEN COALESCE(a.has_negative_buy_profit_history_flag, 0) = 1
                THEN '04_EXCLUDED_NEGATIVE_BUY_PROFIT'

            WHEN COALESCE(a.sufficient_anchor_history_flag, 0) = 0
                THEN '05_EXCLUDED_INSUFFICIENT_ANCHOR_HISTORY'

            WHEN COALESCE(a.include_in_final_uat_flag, 0) = 0
                THEN '06_EXCLUDED_OTHER_FINAL_UAT_RULE'

            ELSE '99_UNCLASSIFIED'
        END AS dashboard_population_status

    FROM full_portfolio fp

    LEFT JOIN official_scope_attributes a
        ON fp.run_id = a.run_id
       AND fp.mtrl_num = a.mtrl_num
       AND COALESCE(fp.ndc_num, 'UNKNOWN') = COALESCE(a.ndc_num, 'UNKNOWN')
),

summary AS (

    SELECT
        dashboard_population_status,

        COUNT(DISTINCT CONCAT(mtrl_num, '||', COALESCE(ndc_num, 'UNKNOWN'))) AS material_ndc_cnt,

        SUM(full_actual_wac) AS actual_wac,
        SUM(full_actual_buy_profit) AS actual_buy_profit,
        SUM(full_forecast_buy_profit) AS forecast_buy_profit

    FROM classified

    GROUP BY
        dashboard_population_status
),

total_portfolio AS (

    SELECT
        SUM(material_ndc_cnt) AS total_material_ndc_cnt,
        SUM(actual_wac) AS total_actual_wac,
        SUM(actual_buy_profit) AS total_actual_buy_profit,
        SUM(forecast_buy_profit) AS total_forecast_buy_profit

    FROM summary
)

SELECT
    s.dashboard_population_status,

    s.material_ndc_cnt,
    t.total_material_ndc_cnt,
    s.material_ndc_cnt / NULLIF(t.total_material_ndc_cnt, 0) AS pct_of_full_portfolio_products,

    s.actual_wac,
    t.total_actual_wac,
    s.actual_wac / NULLIF(t.total_actual_wac, 0) AS pct_of_full_portfolio_wac,

    s.actual_buy_profit,
    t.total_actual_buy_profit,
    s.actual_buy_profit / NULLIF(t.total_actual_buy_profit, 0) AS pct_of_full_portfolio_buy_profit,

    s.forecast_buy_profit,
    t.total_forecast_buy_profit,
    s.forecast_buy_profit / NULLIF(t.total_forecast_buy_profit, 0) AS pct_of_full_portfolio_forecast_buy_profit

FROM summary s
CROSS JOIN total_portfolio t

ORDER BY
    s.dashboard_population_status
;



--Demo 1e
/* QC: Accuracy performance broken out by the same bridge/exclusion buckets as DEMO-1d.
   Extends the classification logic with error metrics per group:
     dollar_variance        — signed forecast minus actual
     variance_pct           — signed variance / |actual|
     abs_error_buy_profit   — sum of |forecast - actual| across all months
     buy_profit_wape_on_abs_buy_profit — WAPE denominated by |actual buy profit|
     buy_profit_wape_on_wac            — WAPE denominated by actual WAC
   pct_of_total_abs_error shows which exclusion group contributes the most absolute
   error dollars to the full portfolio, helping prioritize which population to address.
   All error metrics are sourced from ALL_ROWS; exclusion flags are joined from
   EXCL_WAC_DECREASE to keep classification consistent with DEMO-1d. */
-- Accuracy performance by current dashboard bridge / exclusion group

WITH full_portfolio AS (

    SELECT
        run_id,
        mtrl_num,
        ndc_num,

        SUM(COALESCE(actual_monthly_wac, 0.0)) AS actual_wac,
        SUM(COALESCE(actual_monthly_buy_profit, 0.0)) AS actual_buy_profit,
        SUM(COALESCE(forecast_monthly_buy_profit, 0.0)) AS forecast_buy_profit,

        SUM(
            ABS(
                COALESCE(forecast_monthly_buy_profit, 0.0)
                - COALESCE(actual_monthly_buy_profit, 0.0)
            )
        ) AS abs_error_buy_profit,

        SUM(
            COALESCE(forecast_monthly_buy_profit, 0.0)
            - COALESCE(actual_monthly_buy_profit, 0.0)
        ) AS signed_error_buy_profit

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7

    WHERE run_id = 'BT_2025_01'
      AND eval_scope = 'ALL_ROWS'

    GROUP BY
        run_id,
        mtrl_num,
        ndc_num
),

official_scope_attributes AS (

    SELECT
        run_id,
        mtrl_num,
        ndc_num,

        MAX(COALESCE(historical_wac_decrease_flag, 0)) AS historical_wac_decrease_flag,
        MAX(COALESCE(has_negative_buy_profit_history_flag, 0)) AS has_negative_buy_profit_history_flag,

        MAX(
            CASE
                WHEN anchor_history_bucket IN ('6_11_MONTHS', '12_PLUS_MONTHS')
                    THEN 1
                ELSE 0
            END
        ) AS sufficient_anchor_history_flag,

        MAX(COALESCE(include_in_final_uat_flag, 0)) AS include_in_final_uat_flag

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7

    WHERE run_id = 'BT_2025_01'
      AND eval_scope = 'EXCL_WAC_DECREASE'

    GROUP BY
        run_id,
        mtrl_num,
        ndc_num
),

classified AS (

    SELECT
        fp.run_id,
        fp.mtrl_num,
        fp.ndc_num,

        fp.actual_wac,
        fp.actual_buy_profit,
        fp.forecast_buy_profit,
        fp.abs_error_buy_profit,
        fp.signed_error_buy_profit,

        CASE
            WHEN COALESCE(a.historical_wac_decrease_flag, 0) = 0
             AND COALESCE(a.has_negative_buy_profit_history_flag, 0) = 0
             AND COALESCE(a.sufficient_anchor_history_flag, 0) = 1
             AND COALESCE(a.include_in_final_uat_flag, 0) = 1
                THEN '01_INCLUDED_IN_CURRENT_OFFICIAL_UAT'

            WHEN COALESCE(a.historical_wac_decrease_flag, 0) = 1
             AND COALESCE(a.has_negative_buy_profit_history_flag, 0) = 1
                THEN '02_EXCLUDED_WAC_DECREASE_AND_NEGATIVE_BUY_PROFIT'

            WHEN COALESCE(a.historical_wac_decrease_flag, 0) = 1
                THEN '03_EXCLUDED_WAC_DECREASE'

            WHEN COALESCE(a.has_negative_buy_profit_history_flag, 0) = 1
                THEN '04_EXCLUDED_NEGATIVE_BUY_PROFIT'

            WHEN COALESCE(a.sufficient_anchor_history_flag, 0) = 0
                THEN '05_EXCLUDED_INSUFFICIENT_ANCHOR_HISTORY'

            WHEN COALESCE(a.include_in_final_uat_flag, 0) = 0
                THEN '06_EXCLUDED_OTHER_FINAL_UAT_RULE'

            ELSE '99_UNCLASSIFIED'
        END AS dashboard_population_status

    FROM full_portfolio fp

    LEFT JOIN official_scope_attributes a
        ON fp.run_id = a.run_id
       AND fp.mtrl_num = a.mtrl_num
       AND COALESCE(fp.ndc_num, 'UNKNOWN') = COALESCE(a.ndc_num, 'UNKNOWN')
),

summary AS (

    SELECT
        dashboard_population_status,

        COUNT(DISTINCT CONCAT(mtrl_num, '||', COALESCE(ndc_num, 'UNKNOWN'))) AS material_ndc_cnt,

        SUM(actual_wac) AS actual_wac,
        SUM(actual_buy_profit) AS actual_buy_profit,
        SUM(forecast_buy_profit) AS forecast_buy_profit,

        SUM(forecast_buy_profit) - SUM(actual_buy_profit) AS dollar_variance,

        CASE
            WHEN SUM(actual_buy_profit) <> 0
            THEN (
                SUM(forecast_buy_profit) - SUM(actual_buy_profit)
            ) / ABS(SUM(actual_buy_profit))
        END AS variance_pct,

        SUM(abs_error_buy_profit) AS abs_error_buy_profit,

        CASE
            WHEN SUM(ABS(actual_buy_profit)) <> 0
            THEN SUM(abs_error_buy_profit) / SUM(ABS(actual_buy_profit))
        END AS buy_profit_wape_on_abs_buy_profit,

        CASE
            WHEN SUM(actual_wac) <> 0
            THEN SUM(abs_error_buy_profit) / SUM(actual_wac)
        END AS buy_profit_wape_on_wac

    FROM classified

    GROUP BY
        dashboard_population_status
),

total_portfolio AS (

    SELECT
        SUM(material_ndc_cnt) AS total_material_ndc_cnt,
        SUM(actual_wac) AS total_actual_wac,
        SUM(actual_buy_profit) AS total_actual_buy_profit,
        SUM(forecast_buy_profit) AS total_forecast_buy_profit,
        SUM(abs_error_buy_profit) AS total_abs_error_buy_profit

    FROM summary
)

SELECT
    s.dashboard_population_status,

    s.material_ndc_cnt,
    s.material_ndc_cnt / NULLIF(t.total_material_ndc_cnt, 0) AS pct_of_full_portfolio_products,

    s.actual_wac,
    s.actual_wac / NULLIF(t.total_actual_wac, 0) AS pct_of_full_portfolio_wac,

    s.actual_buy_profit,
    s.actual_buy_profit / NULLIF(t.total_actual_buy_profit, 0) AS pct_of_full_portfolio_buy_profit,

    s.forecast_buy_profit,
    s.forecast_buy_profit / NULLIF(t.total_forecast_buy_profit, 0) AS pct_of_full_portfolio_forecast_buy_profit,

    s.dollar_variance,
    ROUND(100.0 * s.variance_pct, 2) AS variance_pct,

    s.abs_error_buy_profit,
    s.abs_error_buy_profit / NULLIF(t.total_abs_error_buy_profit, 0) AS pct_of_total_abs_error,

    ROUND(100.0 * s.buy_profit_wape_on_abs_buy_profit, 2) AS buy_profit_wape_on_abs_buy_profit_pct,
    ROUND(100.0 * s.buy_profit_wape_on_wac, 4) AS buy_profit_wape_on_wac_pct

FROM summary s
CROSS JOIN total_portfolio t

ORDER BY
    s.dashboard_population_status
;





--Demo 2a
/* QC: Portfolio-level monthly trend direction check for BT_2025_01 / EXCL_WAC_DECREASE.
   Uses LAG to compare each month's actual and forecast buy-profit to the prior month,
   then flags whether each direction is UPWARD_TREND, DOWNWARD_TREND, or FLAT.
   The final column (actual_vs_forecast_trend_match_flag) shows whether forecast
   and actual trend directions agree — a useful directional accuracy check. */
--QC: Portfolio-level monthly trend direction (v7 base)
-----------------------------------------------------------------------------------------------
WITH monthly_with_lag AS (
    SELECT
        run_id,
        eval_scope,
        forecast_month,
        fiscal_year_label,

        actual_buy_profit,
        forecast_buy_profit,
        dollar_variance,
        variance_pct,

        LAG(actual_buy_profit) OVER (
            PARTITION BY run_id, eval_scope
            ORDER BY forecast_month
        ) AS prev_month_actual_buy_profit,

        LAG(forecast_buy_profit) OVER (
            PARTITION BY run_id, eval_scope
            ORDER BY forecast_month
        ) AS prev_month_forecast_buy_profit

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_MONTHLY_PORTFOLIO_QC_v7
)

SELECT
    run_id,
    eval_scope,
    forecast_month,
    fiscal_year_label,

    actual_buy_profit,
    forecast_buy_profit,
    dollar_variance,
    ROUND(100.0 * variance_pct, 2) AS variance_pct,

    prev_month_actual_buy_profit,
    prev_month_forecast_buy_profit,

    actual_buy_profit - prev_month_actual_buy_profit AS actual_month_over_month_change,
    forecast_buy_profit - prev_month_forecast_buy_profit AS forecast_month_over_month_change,

    CASE
        WHEN prev_month_actual_buy_profit IS NULL
            THEN 'NO_PRIOR_MONTH'
        WHEN actual_buy_profit > prev_month_actual_buy_profit
            THEN 'UPWARD_TREND'
        WHEN actual_buy_profit < prev_month_actual_buy_profit
            THEN 'DOWNWARD_TREND'
        ELSE 'FLAT'
    END AS actual_monthly_trend_flag,

    CASE
        WHEN prev_month_forecast_buy_profit IS NULL
            THEN 'NO_PRIOR_MONTH'
        WHEN forecast_buy_profit > prev_month_forecast_buy_profit
            THEN 'UPWARD_TREND'
        WHEN forecast_buy_profit < prev_month_forecast_buy_profit
            THEN 'DOWNWARD_TREND'
        ELSE 'FLAT'
    END AS forecast_monthly_trend_flag,

    CASE
        WHEN prev_month_actual_buy_profit IS NULL
          OR prev_month_forecast_buy_profit IS NULL
            THEN 'NO_PRIOR_MONTH'

        WHEN actual_buy_profit > prev_month_actual_buy_profit
         AND forecast_buy_profit > prev_month_forecast_buy_profit
            THEN 'TREND_DIRECTION_MATCH'

        WHEN actual_buy_profit < prev_month_actual_buy_profit
         AND forecast_buy_profit < prev_month_forecast_buy_profit
            THEN 'TREND_DIRECTION_MATCH'

        WHEN actual_buy_profit = prev_month_actual_buy_profit
         AND forecast_buy_profit = prev_month_forecast_buy_profit
            THEN 'TREND_DIRECTION_MATCH'

        ELSE 'TREND_DIRECTION_MISMATCH'
    END AS actual_vs_forecast_trend_match_flag

FROM monthly_with_lag
WHERE 
    eval_scope = 'EXCL_WAC_DECREASE'
    and 
    run_id='BT_2025_01'
ORDER BY
    run_id,
    eval_scope,
    forecast_month;


--Demo 2b
/* QC: Same month-over-month trend direction check as above, but using the v7b
   portfolio QC table (BUYSIDE_MONTHLY_PORTFOLIO_QC_v7b). Run this alongside
   the v7 version to compare trend behavior across minor pipeline variants. */
--QC: Portfolio-level monthly trend direction (v7b variant)
-----------------------------------------------------------------------------------------------
WITH monthly_with_lag AS (
    SELECT
        run_id,
        eval_scope,
        forecast_month,
        fiscal_year_label,

        actual_buy_profit,
        forecast_buy_profit,
        dollar_variance,
        variance_pct,

        LAG(actual_buy_profit) OVER (
            PARTITION BY run_id, eval_scope
            ORDER BY forecast_month
        ) AS prev_month_actual_buy_profit,

        LAG(forecast_buy_profit) OVER (
            PARTITION BY run_id, eval_scope
            ORDER BY forecast_month
        ) AS prev_month_forecast_buy_profit

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_MONTHLY_PORTFOLIO_QC_v7b
)

SELECT
    run_id,
    eval_scope,
    forecast_month,
    fiscal_year_label,

    actual_buy_profit,
    forecast_buy_profit,
    dollar_variance,
    ROUND(100.0 * variance_pct, 2) AS variance_pct,

    prev_month_actual_buy_profit,
    prev_month_forecast_buy_profit,

    actual_buy_profit - prev_month_actual_buy_profit AS actual_month_over_month_change,
    forecast_buy_profit - prev_month_forecast_buy_profit AS forecast_month_over_month_change,

    CASE
        WHEN prev_month_actual_buy_profit IS NULL
            THEN 'NO_PRIOR_MONTH'
        WHEN actual_buy_profit > prev_month_actual_buy_profit
            THEN 'UPWARD_TREND'
        WHEN actual_buy_profit < prev_month_actual_buy_profit
            THEN 'DOWNWARD_TREND'
        ELSE 'FLAT'
    END AS actual_monthly_trend_flag,

    CASE
        WHEN prev_month_forecast_buy_profit IS NULL
            THEN 'NO_PRIOR_MONTH'
        WHEN forecast_buy_profit > prev_month_forecast_buy_profit
            THEN 'UPWARD_TREND'
        WHEN forecast_buy_profit < prev_month_forecast_buy_profit
            THEN 'DOWNWARD_TREND'
        ELSE 'FLAT'
    END AS forecast_monthly_trend_flag,

    CASE
        WHEN prev_month_actual_buy_profit IS NULL
          OR prev_month_forecast_buy_profit IS NULL
            THEN 'NO_PRIOR_MONTH'

        WHEN actual_buy_profit > prev_month_actual_buy_profit
         AND forecast_buy_profit > prev_month_forecast_buy_profit
            THEN 'TREND_DIRECTION_MATCH'

        WHEN actual_buy_profit < prev_month_actual_buy_profit
         AND forecast_buy_profit < prev_month_forecast_buy_profit
            THEN 'TREND_DIRECTION_MATCH'

        WHEN actual_buy_profit = prev_month_actual_buy_profit
         AND forecast_buy_profit = prev_month_forecast_buy_profit
            THEN 'TREND_DIRECTION_MATCH'

        ELSE 'TREND_DIRECTION_MISMATCH'
    END AS actual_vs_forecast_trend_match_flag

FROM monthly_with_lag
WHERE 
    eval_scope = 'ALL_ROWS'
    and 
    run_id='BT_2025_01'
ORDER BY
    run_id,
    eval_scope,
    forecast_month;



/* QC: Summary of month-over-month trend direction match rate, grouped by
   run_id / eval_scope / fiscal year. Shows what % of forecast months correctly
   predicted the direction (up/down/flat) of the actual buy-profit change.
   A high trend match rate indicates the model captures directional seasonality
   and trend patterns, even if absolute accuracy is not perfect. */
-- QC: Trend direction match rate summary
-------------------------------------

WITH monthly_with_lag AS (
    SELECT
        run_id,
        eval_scope,
        forecast_month,
        fiscal_year_label,

        actual_buy_profit,
        forecast_buy_profit,

        LAG(actual_buy_profit) OVER (
            PARTITION BY run_id, eval_scope
            ORDER BY forecast_month
        ) AS prev_month_actual_buy_profit,

        LAG(forecast_buy_profit) OVER (
            PARTITION BY run_id, eval_scope
            ORDER BY forecast_month
        ) AS prev_month_forecast_buy_profit

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_MONTHLY_PORTFOLIO_QC_v7
),

trend_flags AS (
    SELECT
        run_id,
        eval_scope,
        fiscal_year_label,
        forecast_month,

        CASE
            WHEN prev_month_actual_buy_profit IS NULL
              OR prev_month_forecast_buy_profit IS NULL
                THEN 'NO_PRIOR_MONTH'

            WHEN actual_buy_profit > prev_month_actual_buy_profit
             AND forecast_buy_profit > prev_month_forecast_buy_profit
                THEN 'TREND_DIRECTION_MATCH'

            WHEN actual_buy_profit < prev_month_actual_buy_profit
             AND forecast_buy_profit < prev_month_forecast_buy_profit
                THEN 'TREND_DIRECTION_MATCH'

            WHEN actual_buy_profit = prev_month_actual_buy_profit
             AND forecast_buy_profit = prev_month_forecast_buy_profit
                THEN 'TREND_DIRECTION_MATCH'

            ELSE 'TREND_DIRECTION_MISMATCH'
        END AS actual_vs_forecast_trend_match_flag

    FROM monthly_with_lag
)

SELECT
    run_id,
    eval_scope,
    fiscal_year_label,

    COUNT(*) AS month_cnt,

    SUM(
        CASE
            WHEN actual_vs_forecast_trend_match_flag = 'TREND_DIRECTION_MATCH'
            THEN 1
            ELSE 0
        END
    ) AS trend_match_month_cnt,

    SUM(
        CASE
            WHEN actual_vs_forecast_trend_match_flag = 'TREND_DIRECTION_MISMATCH'
            THEN 1
            ELSE 0
        END
    ) AS trend_mismatch_month_cnt,

    ROUND(
        100.0
        * SUM(
            CASE
                WHEN actual_vs_forecast_trend_match_flag = 'TREND_DIRECTION_MATCH'
                THEN 1
                ELSE 0
            END
        )
        / NULLIF(
            SUM(
                CASE
                    WHEN actual_vs_forecast_trend_match_flag <> 'NO_PRIOR_MONTH'
                    THEN 1
                    ELSE 0
                END
            ),
            0
        ),
        2
    ) AS trend_match_rate_pct

FROM trend_flags

GROUP BY
    run_id,
    eval_scope,
    fiscal_year_label

ORDER BY
    run_id,
    eval_scope,
    fiscal_year_label;


--Demo 3a
/* QC: Fiscal-year portfolio accuracy — BT_2025_01 / EXCL_WAC_DECREASE scope.
   Rolls up actual and forecast buy-profit to the fiscal year level, computes
   total dollar variance and variance %. The primary top-line accuracy metric
   presented to stakeholders. */
-- QC: Fiscal-year portfolio accuracy (EXCL_WAC_DECREASE)
SELECT
    run_id,
    eval_scope,
    fiscal_year_label,

    COUNT(*) AS month_cnt,

    SUM(actual_buy_profit) AS actual_buy_profit,
    SUM(forecast_buy_profit) AS forecast_buy_profit,

    SUM(forecast_buy_profit) - SUM(actual_buy_profit) AS dollar_variance,

    ROUND(
        100.0
        * (
            SUM(forecast_buy_profit) - SUM(actual_buy_profit)
        )
        / ABS(SUM(actual_buy_profit)),
        2
    ) AS dollar_variance_pct

FROM uspd_analytics_den.analytics_gold.BUYSIDE_MONTHLY_PORTFOLIO_QC_v7

WHERE run_id = 'BT_2025_01' 
and eval_scope = 'EXCL_WAC_DECREASE'

GROUP BY
    run_id,
    eval_scope,
    fiscal_year_label

ORDER BY
    run_id,
    eval_scope,
    fiscal_year_label;


--Demo 3b
/* QC: Fiscal-year portfolio accuracy — BT_2025_01 / ALL_ROWS scope.
   Same computation as above but against the full portfolio (no WAC decrease exclusion).
   Useful for showing the scope difference between the official UAT view and all rows. */
-- QC: Fiscal-year portfolio accuracy (ALL_ROWS)
SELECT
    run_id,
    eval_scope,
    fiscal_year_label,

    COUNT(*) AS month_cnt,

    SUM(actual_buy_profit) AS actual_buy_profit,
    SUM(forecast_buy_profit) AS forecast_buy_profit,

    SUM(forecast_buy_profit) - SUM(actual_buy_profit) AS dollar_variance,

    ROUND(
        100.0
        * (
            SUM(forecast_buy_profit) - SUM(actual_buy_profit)
        )
        / ABS(SUM(actual_buy_profit)),
        2
    ) AS dollar_variance_pct

FROM uspd_analytics_den.analytics_gold.BUYSIDE_MONTHLY_PORTFOLIO_QC_v7b

WHERE run_id = 'BT_2025_01' 
and eval_scope = 'ALL_ROWS'

GROUP BY
    run_id,
    eval_scope,
    fiscal_year_label

ORDER BY
    run_id,
    eval_scope,
    fiscal_year_label;


--Demo 3c
/* QC: Monthly bias assessment — BT_2025_01 / EXCL_WAC_DECREASE.
   Counts how many months were over-forecast vs. under-forecast, and reports
   average, worst-case under-, and worst-case over-forecast pct by fiscal year.
   A systematic over/under bias in a particular fiscal year or month signals
   a potential seasonality or rate drift issue. */
-- QC: Monthly bias assessment
SELECT
    run_id,
    eval_scope,
    fiscal_year_label,

    COUNT(*) AS month_cnt,

    SUM(CASE WHEN dollar_variance > 0 THEN 1 ELSE 0 END) AS overforecast_months,
    SUM(CASE WHEN dollar_variance < 0 THEN 1 ELSE 0 END) AS underforecast_months,

    ROUND(AVG(variance_pct) * 100, 2) AS avg_monthly_variance_pct,

    ROUND(MIN(variance_pct) * 100, 2) AS worst_underforecast_month_pct,
    ROUND(MAX(variance_pct) * 100, 2) AS worst_overforecast_month_pct

FROM uspd_analytics_den.analytics_gold.BUYSIDE_MONTHLY_PORTFOLIO_QC_v7
WHERE run_id = 'BT_2025_01' 
and eval_scope = 'EXCL_WAC_DECREASE'
GROUP BY
    run_id,
    eval_scope,
    fiscal_year_label

ORDER BY
    run_id,
    eval_scope,
    fiscal_year_label;

-- Demo 3d
-- QC 3: Monthly Bias Assessment
-- Checks whether the model systematically over- or under-forecasts at the monthly portfolio level.
-- For each fiscal year, counts how many months landed above vs. below actuals and summarizes
-- the average and worst-case variance percentages. A healthy model should show roughly balanced
-- over/under months with a near-zero average variance. Persistent skew in one direction
-- indicates a systematic bias worth investigating.
SELECT
    run_id,
    eval_scope,
    fiscal_year_label,
    COUNT(*) AS month_cnt,
    SUM(CASE WHEN dollar_variance > 0 THEN 1 ELSE 0 END) AS overforecast_months,   -- months where forecast exceeded actuals
    SUM(CASE WHEN dollar_variance < 0 THEN 1 ELSE 0 END) AS underforecast_months,  -- months where forecast fell short of actuals
    ROUND(AVG(variance_pct) * 100, 2) AS avg_monthly_variance_pct,                 -- average monthly bias across the year
    ROUND(MIN(variance_pct) * 100, 2) AS worst_underforecast_month_pct,            -- largest single-month shortfall
    ROUND(MAX(variance_pct) * 100, 2) AS worst_overforecast_month_pct              -- largest single-month overshoot
FROM uspd_analytics_den.analytics_gold.BUYSIDE_MONTHLY_PORTFOLIO_QC_v7b
WHERE run_id = 'BT_2025_01' 
  AND eval_scope = 'ALL_ROWS'
GROUP BY
    run_id,
    eval_scope,
    fiscal_year_label
ORDER BY
    run_id,
    eval_scope,
    fiscal_year_label;
	
	

-- Demo 4a
-- Official vs. Adjusted Pass Rate (EXCL_WAC_DECREASE scope)
-- Compares two pass rate definitions at the product-fiscal year level:
--   - Official pass rate: product is within 10% absolute error, no exceptions
--   - Adjusted pass rate: product passes if within 10% OR had a post-anchor rate shift
--     (i.e., a structural buy rate change after the forecast was locked that explains the miss)
-- The delta between official and adjusted shows how many failures are attributable to
-- rate shifts outside the model's control. Targets are 90% for TOP_100 and 80% for the rest.
-- This query uses the pre-existing top_product_flag from the source table.
WITH product_fy AS (
    SELECT
        run_id,
        eval_scope,

        CASE
            WHEN MONTH(forecast_month) >= 4
            THEN CONCAT('FY', CAST(YEAR(forecast_month) + 1 AS STRING))
            ELSE CONCAT('FY', CAST(YEAR(forecast_month) AS STRING))
        END AS fiscal_year_label,

        mtrl_num,
        ndc_num,

        MAX(mtrl_nme_nvgton) AS mtrl_nme_nvgton,
        MAX(product_family) AS product_family,
        MAX(manufacturer_name) AS manufacturer_name,

        MAX(top_product_flag) AS top_product_flag,
        MAX(top_product_rank) AS top_product_rank,

        SUM(actual_monthly_buy_profit) AS actual_buy_profit,
        SUM(forecast_monthly_buy_profit) AS forecast_buy_profit,

        ABS(
            SUM(forecast_monthly_buy_profit)
            - SUM(actual_monthly_buy_profit)
        ) AS abs_error,

        CASE
            WHEN ABS(SUM(actual_monthly_buy_profit)) > 0
            THEN
                ABS(
                    SUM(forecast_monthly_buy_profit)
                    - SUM(actual_monthly_buy_profit)
                )
                / ABS(SUM(actual_monthly_buy_profit))
        END AS abs_error_pct,

        MAX(post_anchor_buy_rate_shift_flag) AS post_anchor_buy_rate_shift_flag,
        MAX(post_anchor_buy_rate_shift_reason) AS post_anchor_buy_rate_shift_reason

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7_SHIFT

    -- Restrict to products with sufficient anchor history to produce a meaningful forecast
    WHERE include_in_final_uat_flag = 1
      AND anchor_history_bucket IN ('6_11_MONTHS', '12_PLUS_MONTHS')

    GROUP BY
        run_id,
        eval_scope,
        CASE
            WHEN MONTH(forecast_month) >= 4
            THEN CONCAT('FY', CAST(YEAR(forecast_month) + 1 AS STRING))
            ELSE CONCAT('FY', CAST(YEAR(forecast_month) AS STRING))
        END,
        mtrl_num,
        ndc_num
),

scored AS (
    SELECT
        *,

        CASE
            WHEN top_product_flag = 1
            THEN 'TOP_100'
            ELSE 'REST_PRODUCTS'
        END AS product_segment,

        -- Official pass: absolute error within 10% of actual buy profit
        CASE
            WHEN abs_error_pct <= 0.10
            THEN 1
            ELSE 0
        END AS official_pass_flag,

        -- Adjusted pass: also credits products whose miss is explained by a post-anchor rate shift
        CASE
            WHEN abs_error_pct <= 0.10
              OR post_anchor_buy_rate_shift_flag = 1
            THEN 1
            ELSE 0
        END AS adjusted_pass_flag

    FROM product_fy

    -- Exclude zero-actual products to avoid division issues and meaningless error rates
    WHERE actual_buy_profit <> 0
)

SELECT
    run_id,
    eval_scope,
    fiscal_year_label,
    product_segment,

    CASE
        WHEN product_segment = 'TOP_100' THEN 90
        ELSE 80
    END AS target_pass_rate_pct,

    COUNT(*) AS material_cnt,

    SUM(official_pass_flag) AS official_pass_cnt,
    COUNT(*) - SUM(official_pass_flag) AS official_fail_cnt,

    SUM(adjusted_pass_flag) AS adjusted_pass_cnt,
    COUNT(*) - SUM(adjusted_pass_flag) AS adjusted_fail_cnt,

    -- Number of official failures rescued by the post-anchor shift exception
    SUM(
        CASE
            WHEN official_pass_flag = 0
             AND post_anchor_buy_rate_shift_flag = 1
            THEN 1
            ELSE 0
        END
    ) AS recovered_by_post_anchor_shift_cnt,

    ROUND(
        100.0 * SUM(official_pass_flag) / COUNT(*),
        2
    ) AS official_pass_rate_pct,

    ROUND(
        100.0 * SUM(adjusted_pass_flag) / COUNT(*),
        2
    ) AS adjusted_pass_rate_pct,

    SUM(actual_buy_profit) AS total_actual_buy_profit,
    SUM(forecast_buy_profit) AS total_forecast_buy_profit,

    SUM(forecast_buy_profit) - SUM(actual_buy_profit) AS total_dollar_variance,
    SUM(abs_error) AS total_material_level_abs_error

FROM scored

GROUP BY
    run_id,
    eval_scope,
    fiscal_year_label,
    product_segment

HAVING
    run_id = 'BT_2025_01' AND
    eval_scope = 'EXCL_WAC_DECREASE'
ORDER BY
    run_id,
    eval_scope,
    fiscal_year_label,
    product_segment;


-- Demo 4b Base
-- Staging Table: BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7_SHIFT_DASHBOARD
-- Extends the shift-flagged eval detail table with a cross-scope fix for the post-anchor
-- rate shift flags. The source table only populates shift flags for non-ALL_ROWS scopes,
-- so ALL_ROWS rows that match a flagged material/month combination in another scope would
-- otherwise show no flag. This table resolves that by building a shift_lookup from the
-- non-ALL_ROWS scopes and joining it back onto ALL_ROWS rows, ensuring shift context is
-- consistently available across all eval scopes for dashboard use.
CREATE OR REPLACE TABLE uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7_SHIFT_DASHBOARD AS

WITH base AS (
    SELECT
        *
    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7_SHIFT
),

-- Build a lookup of post-anchor shift flags from scopes where they are natively populated
-- (ALL_VALID_ROWS and EXCL_WAC_DECREASE), keyed by run/month/material/NDC
shift_lookup AS (
    SELECT
        run_id,
        forecast_month,
        mtrl_num,
        COALESCE(ndc_num, 'UNKNOWN') AS ndc_num_key,

        MAX(COALESCE(post_anchor_buy_rate_shift_flag, 0)) AS lookup_post_anchor_buy_rate_shift_flag,

        MAX(
            CASE
                WHEN COALESCE(post_anchor_buy_rate_shift_flag, 0) = 1
                THEN post_anchor_buy_rate_shift_reason
            END
        ) AS lookup_post_anchor_buy_rate_shift_reason

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7_SHIFT

    WHERE run_id = 'BT_2025_01'
      AND eval_scope IN ('ALL_VALID_ROWS', 'EXCL_WAC_DECREASE')

    GROUP BY
        run_id,
        forecast_month,
        mtrl_num,
        COALESCE(ndc_num, 'UNKNOWN')
)

SELECT
    b.run_id,
    b.eval_scope,
    b.jump_off_month,
    b.forecast_start_month,
    b.forecast_end_month,
    b.forecast_month,
    b.fiscal_year_label,
    b.mtrl_num,
    b.ndc_num,
    b.mtrl_nme_nvgton,
    b.cust_prod_category,
    b.manufacturer_id,
    b.manufacturer_name,
    b.thera_cls_cd_clean,
    b.thera_cls_dscr,
    b.therapeutic_class,
    b.product_family,
    b.usa_patent_expiry,
    b.forecast_parameter_source,
    b.forecast_parameter_source_rank,
    b.parameter_selection_reason,
    b.base_forecast_buy_profit_rate,
    b.selected_seasonal_factor,
    b.seasonality_source,
    b.seasonality_applied_flag,
    b.seasonality_rate_capped_flag,
    b.forecast_buy_profit_rate_before_seasonality,
    b.material_seasonal_factor,
    b.product_family_seasonal_factor,
    b.forecast_segment,
    b.anchor_signal_status,
    b.anchor_history_bucket,
    b.actual_monthly_wac,
    b.actual_buy_profit_rate,
    b.forecast_buy_profit_rate,
    b.buy_profit_rate_point_diff,
    b.buy_profit_rate_point_abs_diff,
    b.buy_profit_rate_pct_diff,
    b.buy_profit_rate_pct_abs_diff,
    b.actual_monthly_buy_profit,
    b.forecast_monthly_buy_profit,
    b.buy_profit_dollar_diff,
    b.buy_profit_dollar_abs_diff,
    b.buy_profit_dollar_pct_diff,
    b.buy_profit_dollar_pct_abs_diff,
    b.actual_ffs_rate,
    b.forecast_ffs_rate,
    b.ffs_rate_point_diff,
    b.ffs_rate_point_abs_diff,
    b.ffs_rate_pct_diff,
    b.ffs_rate_pct_abs_diff,
    b.actual_monthly_ffs,
    b.forecast_monthly_ffs,
    b.ffs_dollar_diff,
    b.ffs_dollar_abs_diff,
    b.ffs_dollar_pct_diff,
    b.ffs_dollar_pct_abs_diff,
    b.buy_profit_wape_numerator,
    b.ffs_wape_numerator,
    b.wape_denominator_actual_wac,
    b.row_buy_profit_wape_on_wac,
    b.row_ffs_wape_on_wac,
    b.product_total_actual_wac,
    b.product_wac_pct_of_run_scope,
    b.top_product_rank,
    b.top_product_flag,
    b.historical_wac_decrease_flag,
    b.wac_decrease_src,
    b.has_negative_buy_profit_history_flag,
    b.uat_exclusion_flag,
    b.include_in_uat_assessment_flag,
    b.include_in_final_uat_flag,

    -- For ALL_ROWS: backfill shift flag from the lookup built off other scopes.
    -- For all other scopes: use the natively populated flag from the source table.
    CASE
        WHEN b.eval_scope = 'ALL_ROWS'
        THEN COALESCE(l.lookup_post_anchor_buy_rate_shift_flag, 0)
        ELSE COALESCE(b.post_anchor_buy_rate_shift_flag, 0)
    END AS post_anchor_buy_rate_shift_flag,

    CASE
        WHEN b.eval_scope = 'ALL_ROWS'
         AND COALESCE(l.lookup_post_anchor_buy_rate_shift_flag, 0) = 1
        THEN l.lookup_post_anchor_buy_rate_shift_reason
        ELSE b.post_anchor_buy_rate_shift_reason
    END AS post_anchor_buy_rate_shift_reason

FROM base b

LEFT JOIN shift_lookup l
    ON b.run_id = l.run_id
   AND b.forecast_month = l.forecast_month
   AND b.mtrl_num = l.mtrl_num
   AND COALESCE(b.ndc_num, 'UNKNOWN') = l.ndc_num_key
;


-- Demo 4b
-- Official vs. Adjusted Pass Rate (ALL_ROWS scope)
-- Same pass rate comparison as Demo 4a, but run against the full portfolio (ALL_ROWS)
-- rather than the official UAT scope. Because ALL_ROWS is not filtered to EXCL_WAC_DECREASE,
-- the TOP_100 product flag is recalculated here from scratch using WAC rank within this scope,
-- rather than relying on the flag inherited from the source table (which was set under a
-- different population). This ensures the TOP_100 / REST_PRODUCTS split is internally
-- consistent for full-portfolio reporting.
WITH product_fy AS (
    SELECT
        run_id,
        eval_scope,

        CASE
            WHEN MONTH(forecast_month) >= 4
            THEN CONCAT('FY', CAST(YEAR(forecast_month) + 1 AS STRING))
            ELSE CONCAT('FY', CAST(YEAR(forecast_month) AS STRING))
        END AS fiscal_year_label,

        mtrl_num,
        ndc_num,

        MAX(mtrl_nme_nvgton) AS mtrl_nme_nvgton,
        MAX(product_family) AS product_family,
        MAX(manufacturer_name) AS manufacturer_name,

        SUM(actual_monthly_wac) AS actual_wac,

        SUM(actual_monthly_buy_profit) AS actual_buy_profit,
        SUM(forecast_monthly_buy_profit) AS forecast_buy_profit,

        ABS(
            SUM(forecast_monthly_buy_profit)
            - SUM(actual_monthly_buy_profit)
        ) AS abs_error,

        CASE
            WHEN ABS(SUM(actual_monthly_buy_profit)) > 0
            THEN
                ABS(
                    SUM(forecast_monthly_buy_profit)
                    - SUM(actual_monthly_buy_profit)
                )
                / ABS(SUM(actual_monthly_buy_profit))
        END AS abs_error_pct,

        MAX(post_anchor_buy_rate_shift_flag) AS post_anchor_buy_rate_shift_flag,
        MAX(post_anchor_buy_rate_shift_reason) AS post_anchor_buy_rate_shift_reason

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7_SHIFT_DASHBOARD

    GROUP BY
        run_id,
        eval_scope,

        CASE
            WHEN MONTH(forecast_month) >= 4
            THEN CONCAT('FY', CAST(YEAR(forecast_month) + 1 AS STRING))
            ELSE CONCAT('FY', CAST(YEAR(forecast_month) AS STRING))
        END,

        mtrl_num,
        ndc_num
),

-- Re-rank products by WAC within this scope to derive a scope-consistent TOP_100 flag
ranked AS (
    SELECT
        *,

        ROW_NUMBER() OVER (
            PARTITION BY
                run_id,
                eval_scope,
                fiscal_year_label
            ORDER BY
                actual_wac DESC
        ) AS recalculated_top_product_rank,

        CASE
            WHEN ROW_NUMBER() OVER (
                PARTITION BY
                    run_id,
                    eval_scope,
                    fiscal_year_label
                ORDER BY
                    actual_wac DESC
            ) <= 100
            THEN 1
            ELSE 0
        END AS recalculated_top_product_flag

    FROM product_fy
),

scored AS (
    SELECT
        *,

        CASE
            WHEN recalculated_top_product_flag = 1
            THEN 'TOP_100'
            ELSE 'REST_PRODUCTS'
        END AS product_segment,

        -- Official pass: absolute error within 10% of actual buy profit
        CASE
            WHEN abs_error_pct <= 0.10
            THEN 1
            ELSE 0
        END AS official_pass_flag,

        -- Adjusted pass: also credits products whose miss is explained by a post-anchor rate shift
        CASE
            WHEN abs_error_pct <= 0.10
              OR post_anchor_buy_rate_shift_flag = 1
            THEN 1
            ELSE 0
        END AS adjusted_pass_flag

    FROM ranked

    -- Exclude zero-actual products to avoid division issues and meaningless error rates
    WHERE actual_buy_profit <> 0
)

SELECT
    run_id,
    eval_scope,
    fiscal_year_label,
    product_segment,

    CASE
        WHEN product_segment = 'TOP_100' THEN 90
        ELSE 80
    END AS target_pass_rate_pct,

    COUNT(*) AS material_cnt,

    SUM(official_pass_flag) AS official_pass_cnt,
    COUNT(*) - SUM(official_pass_flag) AS official_fail_cnt,

    SUM(adjusted_pass_flag) AS adjusted_pass_cnt,
    COUNT(*) - SUM(adjusted_pass_flag) AS adjusted_fail_cnt,

    -- Number of official failures rescued by the post-anchor shift exception
    SUM(
        CASE
            WHEN official_pass_flag = 0
             AND post_anchor_buy_rate_shift_flag = 1
            THEN 1
            ELSE 0
        END
    ) AS recovered_by_post_anchor_shift_cnt,

    ROUND(
        100.0 * SUM(official_pass_flag) / COUNT(*),
        2
    ) AS official_pass_rate_pct,

    ROUND(
        100.0 * SUM(adjusted_pass_flag) / COUNT(*),
        2
    ) AS adjusted_pass_rate_pct,

    SUM(actual_buy_profit) AS total_actual_buy_profit,
    SUM(forecast_buy_profit) AS total_forecast_buy_profit,

    SUM(forecast_buy_profit) - SUM(actual_buy_profit) AS total_dollar_variance,

    SUM(abs_error) AS total_material_level_abs_error

FROM scored

GROUP BY
    run_id,
    eval_scope,
    fiscal_year_label,
    product_segment

HAVING
    run_id = 'BT_2025_01'
    AND eval_scope = 'ALL_ROWS'

ORDER BY
    run_id,
    eval_scope,
    fiscal_year_label,
    CASE
        WHEN product_segment = 'TOP_100' THEN 1
        ELSE 2
    END;


-- Demo 5a
-- Top 25 Failures by Absolute Dollar Error (EXCL_WAC_DECREASE scope)
-- Identifies the products with the largest absolute dollar misses in the official UAT scope,
-- ranked by abs_error descending. Useful for prioritizing investigation — the products at the
-- top of this list have the most direct impact on overall portfolio accuracy. Note that large
-- dollar errors on high-WAC products (e.g., GLP-1s) may reflect volume-driven misses rather
-- than rate model failures, and should be interpreted with that context in mind.
WITH product_fy AS (
    SELECT
        run_id,
        eval_scope,

        CASE
            WHEN MONTH(forecast_month) >= 4
            THEN CONCAT('FY', CAST(YEAR(forecast_month) + 1 AS STRING))
            ELSE CONCAT('FY', CAST(YEAR(forecast_month) AS STRING))
        END AS fiscal_year_label,

        mtrl_num,
        ndc_num,

        MAX(mtrl_nme_nvgton) AS product_name,
        MAX(product_family) AS product_family,
        MAX(manufacturer_name) AS manufacturer_name,

        MAX(top_product_flag) AS top_product_flag,
        MAX(top_product_rank) AS top_product_rank,

        SUM(actual_monthly_wac) AS actual_wac,
        SUM(actual_monthly_buy_profit) AS actual_buy_profit,
        SUM(forecast_monthly_buy_profit) AS forecast_buy_profit,

        SUM(forecast_monthly_buy_profit)
            - SUM(actual_monthly_buy_profit) AS dollar_variance,

        ABS(
            SUM(forecast_monthly_buy_profit)
            - SUM(actual_monthly_buy_profit)
        ) AS abs_error,

        CASE
            WHEN ABS(SUM(actual_monthly_buy_profit)) > 0
            THEN ABS(
                SUM(forecast_monthly_buy_profit)
                - SUM(actual_monthly_buy_profit)
            ) / ABS(SUM(actual_monthly_buy_profit))
        END AS abs_error_pct

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7

    -- Restrict to products eligible for UAT with sufficient anchor history
    WHERE include_in_final_uat_flag = 1
      AND anchor_history_bucket IN ('6_11_MONTHS', '12_PLUS_MONTHS')

    GROUP BY
        run_id,
        eval_scope,
        CASE
            WHEN MONTH(forecast_month) >= 4
            THEN CONCAT('FY', CAST(YEAR(forecast_month) + 1 AS STRING))
            ELSE CONCAT('FY', CAST(YEAR(forecast_month) AS STRING))
        END,
        mtrl_num,
        ndc_num
)

SELECT
    run_id,
    eval_scope,
    fiscal_year_label,

    mtrl_num,
    ndc_num,
    product_name,
    product_family,
    manufacturer_name,

    top_product_flag,
    top_product_rank,

    actual_buy_profit,
    forecast_buy_profit,

    dollar_variance,
    abs_error,
    ROUND(100 * abs_error_pct, 2) AS abs_error_pct

FROM product_fy

WHERE run_id = 'BT_2025_01'
  AND eval_scope = 'EXCL_WAC_DECREASE'

ORDER BY
    abs_error DESC

LIMIT 25;


-- Demo 5b
-- Top 25 Failures by Absolute Dollar Error (ALL_ROWS scope)
-- Same as Demo 5a but run against the full portfolio without WAC decrease exclusions.
-- TOP_100 membership is recalculated here by WAC rank within the ALL_ROWS population,
-- for the same reason as in Demo 4b: the source table's top_product_flag was derived
-- under a different scope and would not be consistent here.
WITH product_fy AS (
    SELECT
        run_id,
        eval_scope,

        CASE
            WHEN MONTH(forecast_month) >= 4
            THEN CONCAT('FY', CAST(YEAR(forecast_month) + 1 AS STRING))
            ELSE CONCAT('FY', CAST(YEAR(forecast_month) AS STRING))
        END AS fiscal_year_label,

        mtrl_num,
        ndc_num,

        MAX(mtrl_nme_nvgton) AS product_name,
        MAX(product_family) AS product_family,
        MAX(manufacturer_name) AS manufacturer_name,

        SUM(actual_monthly_wac) AS actual_wac,

        SUM(actual_monthly_buy_profit) AS actual_buy_profit,
        SUM(forecast_monthly_buy_profit) AS forecast_buy_profit,

        SUM(forecast_monthly_buy_profit)
            - SUM(actual_monthly_buy_profit) AS dollar_variance,

        ABS(
            SUM(forecast_monthly_buy_profit)
            - SUM(actual_monthly_buy_profit)
        ) AS abs_error,

        CASE
            WHEN ABS(SUM(actual_monthly_buy_profit)) > 0
            THEN ABS(
                SUM(forecast_monthly_buy_profit)
                - SUM(actual_monthly_buy_profit)
            ) / ABS(SUM(actual_monthly_buy_profit))
        END AS abs_error_pct

    FROM uspd_analytics_den.analytics_gold.BUYSIDE_BT_EVAL_DETAIL_CLEAN_v7

    GROUP BY
        run_id,
        eval_scope,
        CASE
            WHEN MONTH(forecast_month) >= 4
            THEN CONCAT('FY', CAST(YEAR(forecast_month) + 1 AS STRING))
            ELSE CONCAT('FY', CAST(YEAR(forecast_month) AS STRING))
        END,
        mtrl_num,
        ndc_num
),

-- Re-rank by WAC within ALL_ROWS to get a scope-consistent product tier assignment
ranked AS (
    SELECT
        *,

        ROW_NUMBER() OVER (
            PARTITION BY
                run_id,
                eval_scope,
                fiscal_year_label
            ORDER BY
                actual_wac DESC
        ) AS recalculated_top_product_rank

    FROM product_fy
)

SELECT
    run_id,
    eval_scope,
    fiscal_year_label,

    mtrl_num,
    ndc_num,
    product_name,
    product_family,
    manufacturer_name,

    CASE
        WHEN recalculated_top_product_rank <= 100
        THEN 'TOP_100'
        ELSE 'REST_PRODUCTS'
    END AS product_segment,

    recalculated_top_product_rank,

    actual_buy_profit,
    forecast_buy_profit,

    dollar_variance,
    abs_error,
    ROUND(100 * abs_error_pct, 2) AS abs_error_pct

FROM ranked

WHERE run_id = 'BT_2025_01'
  AND eval_scope = 'ALL_ROWS'

ORDER BY
    abs_error DESC

LIMIT 25;
