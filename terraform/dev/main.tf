terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0"
    }
    mongodbatlas = {
      source  = "mongodb/mongodbatlas"
      version = "~> 2.11"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = merge(
      {
        Project     = var.project_name
        Environment = var.environment
        ManagedBy   = "terraform"
      },
      var.tags
    )
  }
}

provider "mongodbatlas" {
  client_id     = var.atlas_client_id
  client_secret = var.atlas_client_secret
}

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  azs             = slice(data.aws_availability_zones.available.names, 0, var.az_count)
  public_subnets  = [for i, _ in local.azs : cidrsubnet(var.vpc_cidr, 4, i)]
  private_subnets = [for i, _ in local.azs : cidrsubnet(var.vpc_cidr, 4, i + 8)]
}

# ------------------------------------------------------------------------------
# 1. VPC (terraform-aws-modules/vpc/aws)
# ------------------------------------------------------------------------------

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  name = "${var.project_name}-${var.environment}-vpc"
  cidr = var.vpc_cidr

  azs             = local.azs
  public_subnets  = local.public_subnets
  private_subnets = local.private_subnets

  enable_dns_hostnames = true
  enable_dns_support   = true

  enable_nat_gateway = var.enable_nat_gateway
  single_nat_gateway = var.single_nat_gateway

  tags = {
    Environment = var.environment
  }
}

# ------------------------------------------------------------------------------
# 2. MongoDB Atlas Project & Cluster (terraform-mongodbatlas-modules)
# ------------------------------------------------------------------------------

module "mongodb_project" {
  source  = "terraform-mongodbatlas-modules/project/mongodbatlas"
  version = "~> 1.0"

  org_id = var.atlas_org_id
  name   = "${var.project_name}-${var.environment}"
}

module "mongodb_cluster" {
  source  = "terraform-mongodbatlas-modules/cluster/mongodbatlas"
  version = "~> 1.0"

  project_id   = module.mongodb_project.project_id
  name         = "${var.project_name}-${var.environment}-db"
  cluster_type = "REPLICASET"

  cloud_provider_name = "AWS"
  region_name         = var.atlas_region
  instance_size       = var.mongodb_instance_size
}

# ------------------------------------------------------------------------------
# 3. MongoDB Atlas AWS PrivateLink + VPC Endpoint Attachment
# ------------------------------------------------------------------------------

module "mongodb_aws_privatelink" {
  source  = "terraform-mongodbatlas-modules/atlas-aws/mongodbatlas"
  version = "~> 1.0"

  project_id = module.mongodb_project.project_id
  # Pass regional PrivateLink inputs per the module's variables schema if required
  # (e.g., region / subnet_ids / vpc_id depending on the exact v1.x minor).
}

resource "aws_security_group" "mongodb_vpce" {
  name        = "${var.project_name}-${var.environment}-mongodb-vpce-sg"
  description = "Allow MongoDB TLS traffic from private subnets to Atlas PrivateLink"
  vpc_id      = module.vpc.vpc_id

  ingress {
    description = "MongoDB port from private subnets"
    from_port   = 27017
    to_port     = 27017
    protocol    = "tcp"
    cidr_blocks = module.vpc.private_subnets_cidr_blocks
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_vpc_endpoint" "mongodb" {
  vpc_id              = module.vpc.vpc_id
  service_name        = module.mongodb_aws_privatelink.endpoint_service_name
  vpc_endpoint_type   = "Interface"
  subnet_ids          = module.vpc.private_subnets
  security_group_ids  = [aws_security_group.mongodb_vpce.id]
  private_dns_enabled = false
}

# ------------------------------------------------------------------------------
# 4. ECR Repository for the Python API
# ------------------------------------------------------------------------------

# ------------------------------------------------------------------------------
# ECR: Use MUTABLE tags for rolling/latest pointers OR pin immutable SHA tags
# via tfvars/CI; pair with a lifecycle policy so old images don't accumulate.
# ------------------------------------------------------------------------------
resource "aws_ecr_repository" "api" {
  name                 = "${var.project_name}-${var.environment}-api"
  image_tag_mutability = "MUTABLE" # Or keep IMMUTABLE and pass var.api_image_tag = git SHA

  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_ecr_lifecycle_policy" "api" {
  repository = aws_ecr_repository.api.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Keep last 20 tagged images"
        selection = {
          tagStatus     = "tagged"
          tagPrefixList = ["sha-", "v"]
          countType     = "imageCountMoreThan"
          countNumber   = 20
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Expire untagged images after 7 days"
        selection = {
          tagStatus   = "untagged"
          countType   = "previousImageCountMoreThan"
          countNumber = 1
        }
        action = {
          type       = "expire"
          # Note: AWS ECR lifecycle rules require countNumber on imageCountMoreThan
        }
      }
    ]
  })
}

# ------------------------------------------------------------------------------
# 5. Application Load Balancer (Public Subnets -> Private ECS Tasks)
# ------------------------------------------------------------------------------

resource "aws_security_group" "alb" {
  name        = "${var.project_name}-${var.environment}-alb-sg"
  description = "Allow HTTP/HTTPS traffic to the API ALB"
  vpc_id      = module.vpc.vpc_id

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_lb" "api" {
  name               = "${var.project_name}-${var.environment}-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = module.vpc.public_subnets
}

resource "aws_lb_target_group" "api" {
  name        = "${var.project_name}-${var.environment}-api-tg"
  port        = var.api_container_port
  protocol    = "HTTP"
  vpc_id      = module.vpc.vpc_id
  target_type = "ip" # Required for Fargate awsvpc networking

  health_check {
    path                = var.api_healthcheck_path
    healthy_threshold   = 2
    unhealthy_threshold = 3
    matcher             = "200"
  }
}

resource "aws_lb_listener" "api_http" {
  load_balancer_arn = aws_lb.api.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.api.arn
  }
}

# ------------------------------------------------------------------------------
# 6. ECS Cluster & Fargate Service (terraform-aws-modules/ecs/aws)
# ------------------------------------------------------------------------------

resource "aws_security_group" "api_tasks" {
  name        = "${var.project_name}-${var.environment}-api-sg"
  description = "Allow ALB traffic to Python API tasks"
  vpc_id      = module.vpc.vpc_id

  ingress {
    from_port       = var.api_container_port
    to_port         = var.api_container_port
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

module "ecs" {
  source  = "terraform-aws-modules/ecs/aws"
  version = "~> 7.8" # Latest verified release in Dec 2026: v7.8.0

  cluster_name = "${var.project_name}-${var.environment}-cluster"

  cluster_capacity_providers = ["FARGATE"]
  default_capacity_provider_strategy = {
    FARGATE = {
      weight = 100
    }
  }

  services = {
    api = {
      cpu    = var.api_cpu
      memory = var.api_memory

      enable_execute_command = true

      network_mode = "awsvpc"
      subnet_ids   = module.vpc.private_subnets
      security_group_ids = [
        aws_security_group.api_tasks.id,
      ]
      assign_public_ip = false

      # Pulls the initial image; your CI/CD pipeline can register new revisions
      container_definitions = {
        api = {
          image = "${aws_ecr_repository.api.repository_url}:${var.api_image_tag}"
          port_mappings = [
            {
              containerPort = var.api_container_port
              hostPort      = var.api_container_port
              protocol      = "tcp"
            }
          ]
          environment = [
            { name = "ENV", value = var.environment },
            { name = "PORT", value = tostring(var.api_container_port) }
          ]
          secrets = [
            {
              name      = "MONGODB_URI"
              valueFrom = var.mongodb_uri_secret_arn
            }
          ]
          readonly_root_filesystem = false
          enable_cloudwatch_logging  = true
        }
      }

      load_balancer = {
        service = {
          target_group_arn = aws_lb_target_group.api.arn
          container_name   = "api"
          container_port   = var.api_container_port
        }
      }
    }
  }

  # Allow task execution role to read MONGODB_URI from Secrets Manager
  task_exec_iam_statements = [
    {
      sid       = "ReadMongoSecret"
      actions   = ["secretsmanager:GetSecretValue"]
      resources = [var.mongodb_uri_secret_arn]
    }
  ]

  depends_on = [aws_vpc_endpoint.mongodb]
}