This file explains how to deploy the application and the architectural decisions made

Application is separated in 3 folders

api -> api code and tests
terraform -> infrastructure files
workflows -> deployment and rollback workflows

Api folder contain the application code with tests to verify integrity, the tests are run as part of the deployment workflow in  Run folder tests


Terraform folder contain the infrastructure necessary to run the application

3 environments 
dev
stage
production

each environment has its only files

modules folders with each module necessary to run

the main file contain: 

vpc for the mongodb
mongodb instance to run application
loadbalancer to manage the load of the application
ECS Cluster with Fargate as orchestration of the application
