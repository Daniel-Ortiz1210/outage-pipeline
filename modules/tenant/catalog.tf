# Glue Data Catalog for the tenant: curated Iceberg tables (what analysts query)
# and staging tables (what the transform MERGEs from). All schemas live here.
#
# Curated bucket layout:
#   iceberg/<table>/                 Iceberg data (Parquet) + metadata
#   staging/<route>/run_id=<id>/     JSON lines written by the transform (7 days)
#   quarantine/<route>/run_id=<id>/  invalid rows with the reason (90 days)
#
# No partitioning: the whole history is ~100 MB, so partitions would only add
# small files. Iceberg can add one later (ALTER TABLE ... ADD PARTITION FIELD)
# without rewriting data. See DECISIONS.md.

locals {
  glue_database  = "op_${var.tenant}_${var.environment}" # Glue/Athena: no hyphens
  curated_bucket = aws_s3_bucket.this["curated"].bucket

  measure_columns = [
    { name = "capacity_mw", type = "double", comment = "Fleet capacity in scope, MW" },
    { name = "outage_mw", type = "double", comment = "Capacity offline, MW" },
    { name = "percent_outage", type = "double", comment = "outage / capacity, percent (as published by EIA)" },
  ]
  lineage_columns = [
    { name = "_run_id", type = "string", comment = "Pipeline run that last wrote this row" },
    { name = "_ingested_at", type = "timestamp", comment = "When that run transformed it (UTC)" },
  ]
  period    = { name = "period", type = "date", comment = "Day (natural key)" }
  facility  = { name = "facility_id", type = "string", comment = "EIA plant code (natural key)" }
  plantname = { name = "facility_name", type = "string", comment = "Plant name (descriptive)" }
  generator = { name = "generator_id", type = "string", comment = "Unit id within the plant (natural key)" }

  curated_tables = {
    national_outages = {
      description = "US nuclear outages per day. Key: period."
      columns     = concat([local.period], local.measure_columns, local.lineage_columns)
    }
    facility_outages = {
      description = "Nuclear outages per plant per day. Key: period, facility_id."
      columns     = concat([local.period, local.facility, local.plantname], local.measure_columns, local.lineage_columns)
    }
    generator_outages = {
      description = "Nuclear outages per generating unit per day. Key: period, facility_id, generator_id."
      columns     = concat([local.period, local.facility, local.plantname, local.generator], local.measure_columns, local.lineage_columns)
    }
    fleet_offline_share = { # US09
      description = "Share of total US nuclear fleet capacity offline per day (US09). Key: period."
      columns = concat([local.period,
        { name = "capacity_mw", type = "double", comment = "Total fleet capacity, MW" },
        { name = "outage_mw", type = "double", comment = "Capacity offline, MW" },
        { name = "offline_share", type = "double", comment = "outage_mw / capacity_mw, 0..1, unrounded" },
      ], local.lineage_columns)
    }
  }

  # Staging mirrors what transform.py writes: typed values, dates as strings.
  staging_measures = [for c in local.measure_columns : { name = c.name, type = "double", comment = "" }]
  staging_tail     = [{ name = "ingested_at", type = "string", comment = "ISO-8601 UTC" }]
  staging_tables = {
    us        = concat([{ name = "period", type = "string", comment = "" }], local.staging_measures, local.staging_tail)
    facility  = concat([for n in ["period", "facility_id", "facility_name"] : { name = n, type = "string", comment = "" }], local.staging_measures, local.staging_tail)
    generator = concat([for n in ["period", "facility_id", "facility_name", "generator_id"] : { name = n, type = "string", comment = "" }], local.staging_measures, local.staging_tail)
  }
}

resource "aws_glue_catalog_database" "this" {
  name        = local.glue_database
  description = "Outage Pipeline curated datasets for ${var.tenant} (${var.environment})"
}

# Iceberg v2 tables created through Glue's open-table-format API, so the
# catalog (not a script) owns them and destroy removes them.
resource "aws_glue_catalog_table" "curated" {
  for_each      = local.curated_tables
  name          = each.key
  database_name = aws_glue_catalog_database.this.name
  description   = each.value.description
  table_type    = "EXTERNAL_TABLE"

  open_table_format_input {
    iceberg_input {
      metadata_operation = "CREATE"
      version            = "2"
    }
  }

  storage_descriptor {
    location = "s3://${local.curated_bucket}/iceberg/${each.key}"
    dynamic "columns" {
      for_each = each.value.columns
      content {
        name    = columns.value.name
        type    = columns.value.type
        comment = columns.value.comment
      }
    }
  }

  lifecycle {
    # Every MERGE commits a new Iceberg snapshot and Athena updates the
    # table's metadata_location parameter: that's data, not configuration.
    ignore_changes = [parameters]
  }
}

# Staging: one JSON-lines table per route, partitioned by run_id with
# partition projection ("injected"): queries must say WHERE run_id = '...',
# and no partitions ever need to be registered.
resource "aws_glue_catalog_table" "staging" {
  for_each      = local.staging_tables
  name          = "staging_${each.key}"
  database_name = aws_glue_catalog_database.this.name
  description   = "Transform staging for route ${each.key}; source of the MERGE. Not for analysts."
  table_type    = "EXTERNAL_TABLE"

  parameters = {
    "classification"            = "json"
    "projection.enabled"        = "true"
    "projection.run_id.type"    = "injected"
    "storage.location.template" = "s3://${local.curated_bucket}/staging/${each.key}/run_id=$${run_id}/"
  }

  partition_keys {
    name = "run_id"
    type = "string"
  }

  storage_descriptor {
    location      = "s3://${local.curated_bucket}/staging/${each.key}/"
    input_format  = "org.apache.hadoop.mapred.TextInputFormat"
    output_format = "org.apache.hadoop.hive.ql.io.HiveIgnoreKeyTextOutputFormat"
    ser_de_info {
      serialization_library = "org.openx.data.jsonserde.JsonSerDe"
    }
    dynamic "columns" {
      for_each = each.value
      content {
        name = columns.value.name
        type = columns.value.type
      }
    }
  }
}
