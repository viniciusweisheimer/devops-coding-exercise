This is a README.md file related to both pipelines, explaining their usage and some notable variables

deployment.yml - default deploy pipeline, use to deploy the application you implemented

rollback.yml - rollback pipeline to be used when rollback to old application is necessary
variables :
reason:
        description: 'Incident or audit reason for the rollback'
        required: false
        type: string
        default: 'Manual rollback via GitHub Actions'

use this variable to describe the reason of the rollback also with the incident ticket
