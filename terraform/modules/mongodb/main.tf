resource "mongodbatlas_project" "this" {
  name   = var.project_name
  org_id = var.org_id
  tags   = var.tags
}

resource "mongodbatlas_project_ip_access_list" "allowed_cidrs" {
  for_each = toset(var.allowed_cidrs)

  project_id = mongodbatlas_project.this.id
  cidr_block = each.value
  comment    = "Managed by Terraform"
}

resource "random_password" "db_password" {
  length           = 24
  special          = true
  override_special = "!@#%^&*()-_=+"
}

resource "mongodbatlas_database_user" "app" {
  project_id         = mongodbatlas_project.this.id
  username           = var.db_username
  password           = random_password.db_password.result
  auth_database_name = var.auth_database_name

  roles {
    role_name     = "readWriteAnyDatabase"
    database_name = "admin"
  }

  depends_on = [mongodbatlas_project_ip_access_list.allowed_cidrs]
}

resource "mongodbatlas_advanced_cluster" "this" {
  project_id   = mongodbatlas_project.this.id
  name         = var.cluster_name
  cluster_type = "REPLICASET"

  mongo_db_major_version = var.mongodb_major_version
  backup_enabled         = var.backup_enabled

  replication_specs = [
    {
      region_configs = [
        {
          priority      = 7
          provider_name = var.cloud_provider
          region_name   = var.atlas_region
          electable_specs = {
            instance_size = var.instance_size
            node_count    = 3
          }
        }
      ]
    }
  ]

  tags = var.tags
}