# ==========================================
# Raw Database (external table over the DMS parquet files)
# ==========================================

resource "aws_glue_catalog_database" "raw" {
  name = "tutoring_raw"
}

# ==========================================
# Bronze Database
# ==========================================

resource "aws_glue_catalog_database" "bronze" {
  name = var.database_name
}

# ==========================================
# Silver Database
# ==========================================

resource "aws_glue_catalog_database" "silver" {
  name = "tutoring_silver"
}

# ==========================================
# Gold Database
# ==========================================

resource "aws_glue_catalog_database" "gold" {
  name = "tutoring_gold"
}

# ==========================================
# Quarantine Database (bad rows from Bronze -> Silver; tables in athena/quarantine.tf)
# ==========================================

resource "aws_glue_catalog_database" "quarantine" {
  name = "tutoring_quarantine"
}
