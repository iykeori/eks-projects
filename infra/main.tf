# ================================================================
# Reused modules from terraform_module_git (same as Project 6)
# ================================================================

# Network: VPC, 6 subnets in 2 AZs, internet gateway
module "vpc" {
  source            = "git::ssh://git@github.com/iykeori/terraform_module_git.git//vpc"
  region            = "us-east-1"
  project_name      = "nest"
  environment       = "dev"
  project_directory = "nest-eks"

  vpc_cidr                     = "10.0.0.0/16"
  public_subnet_az1_cidr       = "10.0.0.0/24"
  public_subnet_az2_cidr       = "10.0.1.0/24"
  private_app_subnet_az1_cidr  = "10.0.2.0/24"
  private_app_subnet_az2_cidr  = "10.0.3.0/24"
  private_data_subnet_az1_cidr = "10.0.4.0/24"
  private_data_subnet_az2_cidr = "10.0.5.0/24"
}

# Outbound internet for private subnets (nodes pull images through it)
module "nat-gateway" {
  source                     = "git::ssh://git@github.com/iykeori/terraform_module_git.git//nat-gateway"
  environment                = module.vpc.environment
  public_subnet_az1_id       = module.vpc.public_subnet_az1_id
  internet_gateway           = module.vpc.internet_gateway
  vpc_id                     = module.vpc.vpc_id
  private_app_subnet_az1_id  = module.vpc.private_app_subnet_az1_id
  private_app_subnet_az2_id  = module.vpc.private_app_subnet_az2_id
  private_data_subnet_az1_id = module.vpc.private_data_subnet_az1_id
  private_data_subnet_az2_id = module.vpc.private_data_subnet_az2_id
}

# Security groups: we use the db, migrate-server and EICE groups here
module "security-groups" {
  source       = "git::ssh://git@github.com/iykeori/terraform_module_git.git//security-groups"
  environment  = module.vpc.environment
  project_name = module.vpc.project_name
  vpc_id       = module.vpc.vpc_id
  vpc_cidr     = module.vpc.vpc_cidr
}

# TLS certificate for iykeori.com and *.iykeori.com (used by the NLB)
module "acm" {
  source            = "git::ssh://git@github.com/iykeori/terraform_module_git.git//acm"
  domain_name       = "iykeori.com"
  alternative_names = "*.iykeori.com"
}

# Reads the existing "dev-secrets" secret (created manually in the console)
module "secret-manager" {
  source      = "git::ssh://git@github.com/iykeori/terraform_module_git.git//secrets-manager"
  secret_name = "dev-secrets"
}

# MySQL database in the private data subnets
module "rds" {
  source                     = "git::ssh://git@github.com/iykeori/terraform_module_git.git//rds"
  environment                = module.vpc.environment
  project_name               = module.vpc.project_name
  private_data_subnet_az1_id = module.vpc.private_data_subnet_az1_id
  private_data_subnet_az2_id = module.vpc.private_data_subnet_az2_id
  database_engine            = "mysql"
  multi_az_deployment        = false
  database_instance_class    = "db.t3.micro"
  rds_db_username            = module.secret-manager.rds_db_username
  rds_db_password            = module.secret-manager.rds_db_password
  rds_db_name                = module.secret-manager.rds_db_name
  database_security_group_id = module.security-groups.database_security_group_id
  availability_zone_1        = module.vpc.availability_zone_1
  publicly_accessible        = false
}

# Instance profile so the Flyway server can download the SQL file from S3
module "iam-ec2_instance_profile" {
  source       = "git::ssh://git@github.com/iykeori/terraform_module_git.git//iam/ec2-instance-profile"
  environment  = module.vpc.environment
  project_name = module.vpc.project_name
}

# One-off EC2 that loads V1__nest.sql into RDS with Flyway, then shuts down
module "data_migrate_ec2" {
  source                              = "git::ssh://git@github.com/iykeori/terraform_module_git.git//data-migrate"
  amazon_linux_ami_id                 = "ami-07ff62358b87c7116"
  ec2_instance_type                   = "t2.micro"
  private_app_subnet_az1_id           = module.vpc.private_app_subnet_az1_id
  db_migrate_server_security_group_id = module.security-groups.db_migrate_server_security_group_id
  ec2_instance_profile_role_name      = module.iam-ec2_instance_profile.ec2_instance_profile_role_name
  flyway_version                      = "11.19.1"
  sql_script_s3_uri                   = "s3://dev-iykenote-app-webfiles/Project2/V1__nest.sql"
  rds_endpoint                        = split(":", module.rds.rds_endpoint)[0]
  rds_db_name                         = module.secret-manager.rds_db_name
  rds_db_username                     = module.secret-manager.rds_db_username
  rds_db_password                     = module.secret-manager.rds_db_password
  environment                         = module.vpc.environment
  project_name                        = module.vpc.project_name
}

# SSH into private servers (Flyway) without a bastion
module "eice" {
  source                    = "git::ssh://git@github.com/iykeori/terraform_module_git.git//eice"
  private_app_subnet_az2_id = module.vpc.private_app_subnet_az2_id
  eice_security_group_id    = module.security-groups.eice_security_group_id
  environment               = module.vpc.environment
  project_name              = module.vpc.project_name
}
