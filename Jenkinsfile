// MediGuard CI/CD pipeline
// Trigger: GitHub webhook (via smee.io relay), with slow SCM polling as a fallback.
// Checkout -> Test (pytest in a container) -> Build image
//   -> Security scan (Bandit SAST + Trivy image scan, in parallel; gates everything below)
//   -> Smoke test -> Push to Docker Hub -> Sign (Cosign) -> Deploy to Kubernetes (Ansible)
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
        // Primary trigger: GitHub sends a push webhook -> smee.io relay ->
        // Jenkins /github-webhook/ ("GitHub hook trigger for GITScm polling").
        // Builds start within seconds of a push; the payload is HMAC-verified
        // with a shared secret, so forged webhooks are rejected.
        githubPush()
        // Safety net: if the relay is ever down, still pick up commits within ~15 min.
        pollSCM('H/15 * * * *')
    }

    environment {
        IMAGE      = "2023108/mediguard"
        TAG        = "${env.BUILD_NUMBER}"
        TEST_IMAGE = "mediguard-test:${env.BUILD_NUMBER}"
        TEST_CTR   = "mg-test-${env.BUILD_NUMBER}"
        SMOKE_CTR  = "mg-smoke-${env.BUILD_NUMBER}"
        BANDIT_CTR = "mg-bandit-${env.BUILD_NUMBER}"
        // Pinned on purpose: Trivy 0.69.4-0.69.6 and `latest` were hijacked in
        // March 2026 (GHSA-69fq-xp46-6x23). 0.69.3 is named safe by the advisory,
        // and pinning the digest means a re-pushed tag can never swap the image.
        TRIVY      = "aquasec/trivy:0.69.3@sha256:bcc376de8d77cfe086a917230e818dc9f8528e3c852f7b1aff648949b6258d1c"
        // Vault (NodePort on the minikube node) holds the database credentials.
        VAULT_ADDR = "http://192.168.49.2:30820"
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

        stage('Security scan') {
            // Security gate: nothing below this stage (push, deploy) runs if
            // either scanner finds a HIGH/CRITICAL problem.
            parallel {
                stage('SAST: Bandit') {
                    steps {
                        // Static analysis of our Python source. Full report kept as an
                        // artifact; the build fails on any HIGH-severity finding.
                        sh '''
                            docker run --name "$BANDIT_CTR" "$TEST_IMAGE" sh -c '
                                mkdir -p reports
                                bandit -r app -f html -o reports/bandit.html --exit-zero
                                bandit -r app -lll -ii
                            '
                        '''
                    }
                    post {
                        always {
                            sh '''
                                mkdir -p reports
                                docker cp "$BANDIT_CTR":/app/reports/bandit.html reports/bandit.html || true
                                docker rm -f "$BANDIT_CTR" || true
                            '''
                        }
                    }
                }
                stage('Image scan: Trivy') {
                    steps {
                        // Scans the built image (OS packages + Python libraries) for known
                        // CVEs. Full table kept as an artifact; the build fails on any
                        // HIGH/CRITICAL vulnerability that has a fix available.
                        sh '''
                            mkdir -p reports
                            docker run --rm \
                                -v /var/run/docker.sock:/var/run/docker.sock \
                                -v trivy-cache:/root/.cache/ \
                                "$TRIVY" image --scanners vuln --format table \
                                "$IMAGE:$TAG" > reports/trivy.txt
                            docker run --rm \
                                -v /var/run/docker.sock:/var/run/docker.sock \
                                -v trivy-cache:/root/.cache/ \
                                "$TRIVY" image --scanners vuln --ignore-unfixed \
                                --severity HIGH,CRITICAL --exit-code 1 \
                                "$IMAGE:$TAG"
                        '''
                    }
                }
            }
            post {
                always {
                    archiveArtifacts artifacts: 'reports/bandit.html, reports/trivy.txt', allowEmptyArchive: true
                }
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

        stage('Sign image') {
            steps {
                // Sign the exact image digest we just pushed with the team's private
                // key (stored only in Jenkins). Kyverno in the cluster checks this
                // signature against cosign/cosign.pub before any pod may run.
                // The Push stage's `docker login` is still active, so cosign can
                // upload the signature next to the image on Docker Hub.
                withCredentials([file(credentialsId: 'cosign-key', variable: 'COSIGN_KEY'),
                                 string(credentialsId: 'cosign-password', variable: 'COSIGN_PASSWORD')]) {
                    sh '''
                        DIGEST_REF="$(docker inspect --format='{{index .RepoDigests 0}}' "$IMAGE:$TAG")"
                        echo "Signing $DIGEST_REF"
                        cosign sign --yes --key "$COSIGN_KEY" --tlog-upload=false "$DIGEST_REF"
                        cosign verify --key cosign/cosign.pub --insecure-ignore-tlog=true "$DIGEST_REF" > reports/cosign-verify.json
                        echo "$DIGEST_REF" > reports/image-digest.txt
                        echo "Signature verified for $DIGEST_REF"
                    '''
                }
            }
            post {
                always {
                    archiveArtifacts artifacts: 'reports/image-digest.txt, reports/cosign-verify.json', allowEmptyArchive: true
                }
            }
        }

        stage('Deploy') {
            steps {
                // Ansible reads the DB credentials from Vault (read-only token), rolls
                // the Kubernetes deployment to the image just pushed, waits for the
                // rollout, and checks /version matches this build.
                withCredentials([file(credentialsId: 'kubeconfig-minikube', variable: 'KUBECONFIG'),
                                 string(credentialsId: 'vault-deploy-token', variable: 'VAULT_TOKEN')]) {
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
