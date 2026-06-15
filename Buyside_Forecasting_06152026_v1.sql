
----------------------------------------------------------------------------------------
--Base table for Buyside forecasting
--Granularity       -> Material/NDC/Monthly
--Addnl. Attributes -> Manufacturer name (Fallback-1), Therap Category (Fallback-2), Product Family, LOE
----------------------------------------------------------------------------------------

CREATE TABLE uspd_analytics_den.analytics_gold.Buyside_Forecast_Universe_v1 AS

WITH base_raw AS (
    SELECT
        t_copa.BUSINESS_UNIT,
        t_copa.MTRL_NUM,
        item.NDC_NUM,
        mtrl.MTRL_NME_NVGTON,

        /* =========================================================
           KEEP YOUR EXISTING CATEGORY LOGIC
           NOTE: the duplicate GX branch in the original was unreachable,
                 so this preserves the actual behavior while removing redundancy.
           ========================================================= */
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
                '102', '103', '106', '107', '112', '116', '122', '123',
                '701', '703', '711', '806', '807', '816'
            ) THEN 'DROP SHIP'

            WHEN t_copa.MTRL_GRP2_CD = 'W2' THEN 'GLP-1'
            WHEN t_copa.MTRL_GRP2_CD IN ('R1', 'R2') THEN 'BIOSIMS'
            WHEN t_copa.MTRL_GRP2_CD IN ('V1', 'V2') THEN 'VAX'
            WHEN t_copa.MTRL_GRP2_CD IN ('S1', 'S3', 'S4', 'S5', 'S6') THEN 'APOLLO'
            ELSE 'BX'
        END AS CUST_PROD_CATEGORY,

        DATE_TRUNC('month', t_copa.POST_DT) AS month,
        t_copa.POST_DT,

        /* =========================================================
           NORMALIZE ZERO-LIKE VALUES (e.g. 0E-18 -> 0)
           ========================================================= */
        CASE
            WHEN t_copa.WAC IS NULL THEN 0
            WHEN ABS(CAST(t_copa.WAC AS DOUBLE)) < 1e-9 THEN 0
            ELSE CAST(t_copa.WAC AS DOUBLE)
        END AS WAC,

        CASE
            WHEN t_copa.FFS IS NULL THEN 0
            WHEN ABS(CAST(t_copa.FFS AS DOUBLE)) < 1e-9 THEN 0
            ELSE CAST(t_copa.FFS AS DOUBLE)
        END AS FFS,

        CASE
            WHEN t_copa.VEND_DISC IS NULL THEN 0
            WHEN ABS(CAST(t_copa.VEND_DISC AS DOUBLE)) < 1e-9 THEN 0
            ELSE CAST(t_copa.VEND_DISC AS DOUBLE)
        END AS VEND_DISC,

        CASE
            WHEN t_copa.NET_RDC_FEES IS NULL THEN 0
            WHEN ABS(CAST(t_copa.NET_RDC_FEES AS DOUBLE)) < 1e-9 THEN 0
            ELSE CAST(t_copa.NET_RDC_FEES AS DOUBLE)
        END AS NET_RDC_FEES,

        CASE
            WHEN t_copa.TOTAL_NRGP IS NULL THEN 0
            WHEN ABS(CAST(t_copa.TOTAL_NRGP AS DOUBLE)) < 1e-9 THEN 0
            ELSE CAST(t_copa.TOTAL_NRGP AS DOUBLE)
        END AS TOTAL_NRGP,

        CASE
            WHEN t_copa.BUY_PROFIT IS NULL THEN 0
            WHEN ABS(CAST(t_copa.BUY_PROFIT AS DOUBLE)) < 1e-9 THEN 0
            ELSE CAST(t_copa.BUY_PROFIT AS DOUBLE)
        END AS BUY_PROFIT

    FROM fdp_prod.psas_fdp_usp_gold.vw_pharma_profitability_actuals_fpa t_copa
    LEFT JOIN fdp_prod.psas_fdp_all_gold.vw_q_material_pharma_bw mtrl
        ON t_copa.MTRL_NUM = mtrl.MATERIAL
       AND mtrl.CURR_FLG = 'Y'
    LEFT JOIN uspd_dealpricing_snowflake.edwrpt.dim_item_curr item
        ON CAST(t_copa.MTRL_NUM AS INT) = item.EM_ITEM_NUM
    WHERE 
      mtrl.BUSINESS_UNIT IN ('PSAS') 
      and post_dt between '2024-01-01' and '2026-05-31'
    
),

/* =========================================================
   MONTHLY COLLAPSE
   - price-like fields: MAX as monthly representative value
   - additive fields: SUM
   ========================================================= */
monthly AS (
    SELECT
        BUSINESS_UNIT,
        MTRL_NUM,
        NDC_NUM,
        MTRL_NME_NVGTON,
        month,

        MAX(WAC) AS WAC,
        MAX(FFS) AS FFS,

        SUM(COALESCE(VEND_DISC, 0))   AS VEND_DISC,
        SUM(COALESCE(NET_RDC_FEES, 0)) AS NET_RDC_FEES,
        SUM(COALESCE(TOTAL_NRGP, 0))   AS TOTAL_NRGP,
        SUM(COALESCE(BUY_PROFIT, 0))   AS BUY_PROFIT

    FROM base_raw
    WHERE CUST_PROD_CATEGORY NOT IN ('GX', 'OTC')
    GROUP BY
        BUSINESS_UNIT,
        MTRL_NUM,
        NDC_NUM,
        MTRL_NME_NVGTON,
        month
),

/* =========================================================
   DISTINCT KEYS FOR ATTRIBUTE APPEND
   ========================================================= */
universe_keys AS (
    SELECT DISTINCT
        MTRL_NUM,
        NDC_NUM
    FROM monthly
),

/* =========================================================
   MATERIAL MASTER ATTRIBUTES
   ========================================================= */
mtrl_attr AS (
    SELECT
        MATERIAL,
        VENDOR,
        THRPTC_CLSS_CDE,
        BYNG_DESC,
        ITM_CTVTY_CDE,
        CURR_FLG AS MTRL_CURR_FLG,
        NULLIF(TRIM(CAST(THRPTC_CLSS_CDE AS STRING)), '') AS THRPTC_CLSS_CDE_CLEAN
    FROM fdp_prod.psas_fdp_all_gold.vw_q_material_pharma_bw
    WHERE CURR_FLG = 'Y'
),

/* =========================================================
   MANUFACTURER
   ========================================================= */
mfr_attr AS (
    SELECT
        VENDOR_ID,
        MFG_NAME AS MANUFACTURER_NAME
    FROM fdp_prod.psas_fdp_all_gold.vw_t_manufacturer_pharma_bw
    WHERE CURR_FLG = 'Y'
),

/* =========================================================
   VSTX ATTRIBUTES
   ========================================================= */
vstx_attr AS (
    SELECT
        EM_ITEM_NUM,
        THERAPEUTIC_CLASS,
        SELL_DSCR,
        ATWRT_PROD_FAMILY AS PRODUCT_FAMILY
    FROM (
        SELECT
            EM_ITEM_NUM,
            THERAPEUTIC_CLASS,
            SELL_DSCR,
            ATWRT_PROD_FAMILY,
            ROW_NUMBER() OVER (
                PARTITION BY EM_ITEM_NUM
                ORDER BY EM_ITEM_NUM
            ) AS rn
        FROM uspd_dealpricing_snowflake.rpt.T_DM_VSTX_ITEM
        WHERE EM_ITEM_NUM IS NOT NULL
    ) x
    WHERE rn = 1
),

/* =========================================================
   NDC BRAND NAME
   ========================================================= */
ndc_attr AS (
    SELECT
        NDC_NUM,
        BRND_NAM AS BRAND_NAME
    FROM (
        SELECT
            NDC_NUM,
            BRND_NAM,
            ROW_NUMBER() OVER (
                PARTITION BY NDC_NUM
                ORDER BY NDC_NUM
            ) AS rn
        FROM uspd_dealpricing_snowflake.rpt.T_NDC
        WHERE NDC_NUM IS NOT NULL
    ) x
    WHERE rn = 1
),

/* =========================================================
   AHFS DESCRIPTION
   ========================================================= */
ahfs_attr AS (
    SELECT
        NULLIF(TRIM(CAST(THERA_CLS_CD AS STRING)), '') AS THERA_CLS_CD_CLEAN,
        THERA_CLS_DSCR
    FROM (
        SELECT
            THERA_CLS_CD,
            THERA_CLS_DSCR,
            ROW_NUMBER() OVER (
                PARTITION BY NULLIF(TRIM(CAST(THERA_CLS_CD AS STRING)), '')
                ORDER BY UPDT_DTS DESC
            ) AS rn
        FROM uspd_dealpricing_snowflake.rpt.T_AHFS_THERA_CLS
    ) x
    WHERE rn = 1
),

/* =========================================================
   LOE / PATENT EXPIRY
   ========================================================= */
loe_attr AS (
    SELECT DISTINCT
        UPPER(product) AS PRODUCT_FAMILY,
        usa_patent_expiry
    FROM uspd_analytics_den.analytics_gold.V_PRODUCT_ATTRIBUTE_ODIN
    WHERE usa_patent_expiry IS NOT NULL
),

/* =========================================================
   RANKED ATTRIBUTE APPEND
   ========================================================= */
attrs_ranked AS (
    SELECT
        uk.MTRL_NUM,
        uk.NDC_NUM,

        m.THRPTC_CLSS_CDE,
        a.THERA_CLS_DSCR,
        m.BYNG_DESC,
        m.ITM_CTVTY_CDE,
        m.MTRL_CURR_FLG,

        mf.MANUFACTURER_NAME,
        v.THERAPEUTIC_CLASS,
        v.SELL_DSCR,
        v.PRODUCT_FAMILY,
        nd.BRAND_NAME,
        loe.usa_patent_expiry,

        CASE WHEN m.MATERIAL IS NOT NULL THEN 1 ELSE 0 END AS has_material_match,
        CASE WHEN mf.MANUFACTURER_NAME IS NOT NULL THEN 1 ELSE 0 END AS has_manufacturer_match,
        CASE WHEN v.EM_ITEM_NUM IS NOT NULL THEN 1 ELSE 0 END AS has_vstx_match,
        CASE WHEN a.THERA_CLS_DSCR IS NOT NULL THEN 1 ELSE 0 END AS has_ahfs_match,
        CASE WHEN nd.BRAND_NAME IS NOT NULL THEN 1 ELSE 0 END AS has_ndc_match,
        CASE WHEN loe.usa_patent_expiry IS NOT NULL THEN 1 ELSE 0 END AS has_loe_match,

        ROW_NUMBER() OVER (
            PARTITION BY uk.MTRL_NUM, uk.NDC_NUM
            ORDER BY
                CASE WHEN v.THERAPEUTIC_CLASS IS NOT NULL THEN 0 ELSE 1 END,
                CASE WHEN mf.MANUFACTURER_NAME IS NOT NULL THEN 0 ELSE 1 END,
                CASE WHEN nd.BRAND_NAME IS NOT NULL THEN 0 ELSE 1 END,
                CASE WHEN a.THERA_CLS_DSCR IS NOT NULL THEN 0 ELSE 1 END,
                CASE WHEN loe.usa_patent_expiry IS NOT NULL THEN 0 ELSE 1 END
        ) AS rn

    FROM universe_keys uk
    LEFT JOIN mtrl_attr m
        ON uk.MTRL_NUM = m.MATERIAL
    LEFT JOIN mfr_attr mf
        ON m.VENDOR = mf.VENDOR_ID
    LEFT JOIN vstx_attr v
        ON TRY_CAST(uk.MTRL_NUM AS BIGINT) = v.EM_ITEM_NUM
    LEFT JOIN ndc_attr nd
        ON uk.NDC_NUM = nd.NDC_NUM
    LEFT JOIN ahfs_attr a
        ON m.THRPTC_CLSS_CDE_CLEAN = a.THERA_CLS_CD_CLEAN
    LEFT JOIN loe_attr loe
        ON UPPER(v.PRODUCT_FAMILY) = loe.PRODUCT_FAMILY
),

attrs_dedup AS (
    SELECT
        MTRL_NUM,
        NDC_NUM,
        THERAPEUTIC_CLASS,
        MANUFACTURER_NAME,
        BRAND_NAME,
        PRODUCT_FAMILY,
        SELL_DSCR,
        THRPTC_CLSS_CDE,
        THERA_CLS_DSCR,
        BYNG_DESC,
        ITM_CTVTY_CDE,
        MTRL_CURR_FLG,
        usa_patent_expiry,
        has_material_match,
        has_manufacturer_match,
        has_vstx_match,
        has_ahfs_match,
        has_ndc_match,
        has_loe_match
    FROM attrs_ranked
    WHERE rn = 1
)

/* =========================================================
   FINAL OUTPUT
   ========================================================= */
SELECT
    m.BUSINESS_UNIT,
    m.MTRL_NUM,
    m.NDC_NUM,
    m.MTRL_NME_NVGTON,
    m.month,

    m.WAC,
    m.FFS,
    m.VEND_DISC,
    m.NET_RDC_FEES,
    m.TOTAL_NRGP,
    m.BUY_PROFIT,

    a.THERAPEUTIC_CLASS,
    a.MANUFACTURER_NAME,
    a.BRAND_NAME,
    a.PRODUCT_FAMILY,
    a.SELL_DSCR,
    a.THRPTC_CLSS_CDE,
    a.THERA_CLS_DSCR,
    a.BYNG_DESC,
    a.ITM_CTVTY_CDE,
    a.MTRL_CURR_FLG,
    a.usa_patent_expiry,

    a.has_material_match,
    a.has_manufacturer_match,
    a.has_vstx_match,
    a.has_ahfs_match,
    a.has_ndc_match,
    a.has_loe_match,

    CASE WHEN m.WAC = 0 THEN 1 ELSE 0 END AS zero_wac_flag,
    CASE WHEN m.FFS = 0 THEN 1 ELSE 0 END AS zero_ffs_flag,
    CASE WHEN m.VEND_DISC = 0 THEN 1 ELSE 0 END AS zero_vend_disc_flag,
    CASE WHEN m.NET_RDC_FEES = 0 THEN 1 ELSE 0 END AS zero_net_rdc_flag,
    CASE WHEN m.TOTAL_NRGP = 0 THEN 1 ELSE 0 END AS zero_total_nrgp_flag,
    CASE WHEN m.BUY_PROFIT = 0 THEN 1 ELSE 0 END AS zero_buy_profit_flag

FROM monthly m
LEFT JOIN attrs_dedup a
    ON m.MTRL_NUM = a.MTRL_NUM
   AND m.NDC_NUM  = a.NDC_NUM
;

