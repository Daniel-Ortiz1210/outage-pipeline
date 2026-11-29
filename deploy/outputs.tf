output "name_prefix" {
  value = module.tenant.name_prefix
}

output "bucket_names" {
  value = module.tenant.bucket_names
}

output "kms_key_arn" {
  value = module.tenant.kms_key_arn
}

output "eia_secret_name" {
  value = module.tenant.eia_secret_name
}

output "extract_function_name" {
  value = module.tenant.extract_function_name
}

output "transform_function_name" {
  value = module.tenant.transform_function_name
}

output "glue_database" {
  value = module.tenant.glue_database
}

output "athena_workgroups" {
  value = module.tenant.athena_workgroups
}

output "state_machine_arn" {
  value = module.tenant.state_machine_arn
}

output "event_bus_name" {
  value = module.tenant.event_bus_name
}

output "dlq_url" {
  value = module.tenant.dlq_url
}

output "run_events_queue_url" {
  value = module.tenant.run_events_queue_url
}

output "persona_role_arns" {
  value = module.tenant.persona_role_arns
}
