// MediGuard CI pipeline — Phase 2
// Checkout -> Test (pytest in a container) -> Build image -> Smoke test -> Push to Docker Hub
//   -> Deploy to Kubernetes (Ansible)
//
// Jenkins runs as a Docker container that drives the host's Docker through the
// mounted socket, so every step here uses `docker` rather than a local Python.

pipeline {
    agent any

    options {
        disableConcurrentBuilds()
        buildDiscarder(logRotator(numToKeepStr: '15'))
    }

    triggers {
        // Check GitHub every ~2 minutes; build only when there is a new commit.
        pollSCM('H/2 * * * *')
    }

    environment {
        IMAGE      = "2023108/mediguard"
        TAG        = "${env.BUILD_NUMBER}"
        TEST_IMAGE = "mediguard-test:${env.BUILD_NUMBER}"
        TEST_CTR   = "mg-test-${env.BUILD_NUMBER}"
        SMOKE_CTR  = "mg-smoke-${env.BUILD_NUMBER}"
    }

    stages {
        stage('Checkout') {
            steps {
                checkout scm
            }
        }

        stage('Test') {
            steps {
                // Build the `test` stage of the Dockerfile and run pytest inside it.
                // A failing test makes `docker run` exit non-zero, which fails the build.
                sh '''
                    docker build --target test -t "$TEST_IMAGE" .
                    docker run --name "$TEST_CTR" "$TEST_IMAGE"
                '''
            }
            post {
                always {
                    // Copy the JUnit report out of the (stopped) test container so
                    // Jenkins shows a test-results graph, pass or fail.
                    sh '''
                        mkdir -p reports
                        docker cp "$TEST_CTR":/app/reports/junit.xml reports/junit.xml || true
                        docker rm -f "$TEST_CTR" || true
                    '''
                    junit allowEmptyResults: true, testResults: 'reports/junit.xml'
                }
            }
        }

        stage('Build image') {
            steps {
                sh '''
                    docker build --target runtime \
                        --build-arg BUILD_VERSION="$TAG" \
                        -t "$IMAGE:$TAG" -t "$IMAGE:latest" .
                '''
            }
        }

        stage('Smoke test') {
            steps {
                // Start the real image (SQLite in /tmp, no Postgres needed) and check
                // that it boots and reports the version we just built.
                sh '''
                    docker run -d --name "$SMOKE_CTR" -e DATABASE_URL=sqlite:////tmp/smoke.db "$IMAGE:$TAG"
                    for i in $(seq 1 15); do
                        if docker exec "$SMOKE_CTR" python -c "import urllib.request,json; v=json.load(urllib.request.urlopen('http://localhost:8000/version'))['version']; assert v=='$TAG', v; print('version', v)" 2>/dev/null; then
                            echo "Image boots and reports version $TAG"
                            exit 0
                        fi
                        sleep 2
                    done
                    echo "Smoke test failed - container logs:"
                    docker logs "$SMOKE_CTR"
                    exit 1
                '''
            }
            post {
                always {
                    sh 'docker rm -f "$SMOKE_CTR" || true'
                }
            }
        }

        stage('Push') {
            steps {
                withCredentials([usernamePassword(credentialsId: 'dockerhub-creds',
                                                  usernameVariable: 'DH_USER',
                                                  passwordVariable: 'DH_PASS')]) {
                    sh '''
                        echo "$DH_PASS" | docker login -u "$DH_USER" --password-stdin
                        docker push "$IMAGE:$TAG"
                        docker push "$IMAGE:latest"
                    '''
                }
            }
        }

        stage('Deploy') {
            steps {
                // Ansible rolls the Kubernetes deployment to the image just pushed,
                // waits for the rollout, and checks /version matches this build.
                withCredentials([file(credentialsId: 'kubeconfig-minikube', variable: 'KUBECONFIG')]) {
                    sh '''
                        cd ansible
                        ansible-playbook deploy.yml -e image_tag="$TAG"
                    '''
                }
            }
        }
    }

    post {
        success {
            echo "Pushed ${env.IMAGE}:${env.TAG} to Docker Hub"
        }
        always {
            sh '''
                docker logout || true
                docker rmi "$TEST_IMAGE" || true
            '''
        }
    }
}
