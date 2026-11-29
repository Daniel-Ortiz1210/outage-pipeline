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
