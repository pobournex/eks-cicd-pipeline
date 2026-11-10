pipeline {
  agent { label 'terraform-node' }

  options {
    timestamps()
    disableConcurrentBuilds()
  }

  parameters {
    choice(name: 'ACTION', choices: ['plan', 'apply', 'destroy'], description: 'plan is read-only')
    choice(name: 'TF_DIR', choices: ['03-eks'], description: 'Terraform folder to run')
  }

  stages {
    stage('Checkout') {
      steps { checkout scm }
    }

    stage('Terraform init') {
      steps {
        dir(params.TF_DIR) {
          sh 'terraform init -input=false'
        }
      }
    }

    stage('Terraform validate') {
      steps {
        dir(params.TF_DIR) {
          sh 'terraform validate'
        }
      }
    }

    stage('Terraform plan') {
      steps {
        dir(params.TF_DIR) {
          script {
            def flag = (params.ACTION == 'destroy') ? '-destroy' : ''
            sh "terraform plan -input=false -out=tfplan ${flag}"
          }
        }
      }
    }

    stage('Manual approval') {
      when { expression { params.ACTION != 'plan' } }
      steps {
        timeout(time: 30, unit: 'MINUTES') {
          input message: "Run terraform ${params.ACTION} on ${params.TF_DIR}?", ok: 'Yes, proceed'
        }
      }
    }

    stage('Terraform apply') {
      when { expression { params.ACTION != 'plan' } }
      steps {
        dir(params.TF_DIR) {
          sh 'terraform apply -input=false tfplan'
        }
      }
    }
  }

  post {
    always { cleanWs() }
  }
}