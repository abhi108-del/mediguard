// MediGuard CI/CD pipeline
// Trigger: GitHub webhook (via smee.io relay), with hourly SCM polling as a fallback.
// A failed build emails the team; the next green build emails "back to normal".
// Checkout -> Test (pytest + 90% coverage gate, in a container) -> Build image
//   -> Security scan, in parallel, gating everything below:
//        Bandit (SAST) | Trivy image CVEs + SBOM | Trivy IaC misconfig + secret scan
//   -> Smoke test -> Push to Docker Hub
//   -> Sign + attest SBOM (Cosign) -> Deploy to Kubernetes (Ansible + Vault + Kyverno)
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
        // Safety net: if the relay is ever down, still pick up commits within an hour.
        // (Kept rare on purpose: a poll that lands while a webhook build is running
        // would queue a duplicate build of the same commit.)
        pollSCM('H * * * *')
    }

    parameters {
        // For demonstrating failure alerts: a manual "Build with Parameters" run
        // with this ticked fails on purpose, before anything is built or deployed.
        booleanParam(name: 'SIMULATE_FAILURE', defaultValue: false,
                     description: 'Fail this run on purpose (to test the failure email)')
    }

    environment {
        IMAGE      = "2023108/mediguard"
        TAG        = "${env.BUILD_NUMBER}"
        TEST_IMAGE = "mediguard-test:${env.BUILD_NUMBER}"
        TEST_CTR   = "mg-test-${env.BUILD_NUMBER}"
        SMOKE_CTR  = "mg-smoke-${env.BUILD_NUMBER}"
        BANDIT_CTR = "mg-bandit-${env.BUILD_NUMBER}"
    SCAN_CTR   = "mg-srcscan-${env.BUILD_NUMBER}"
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

        stage('Simulated failure') {
            when { expression { return params.SIMULATE_FAILURE } }
            steps {
                error('Failing on purpose (SIMULATE_FAILURE was ticked) to test the failure email')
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
                    // Copy the JUnit and coverage reports out of the (stopped) test
                    // container so Jenkins shows the test graph, pass or fail.
                    sh '''
                        mkdir -p reports
                        docker cp "$TEST_CTR":/app/reports/. reports/ || true
                        docker rm -f "$TEST_CTR" || true
                    '''
                    junit allowEmptyResults: true, testResults: 'reports/junit.xml'
                    archiveArtifacts artifacts: 'reports/coverage.xml, reports/coverage-html/**', allowEmptyArchive: true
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
                        // Also writes the image's SBOM (CycloneDX): the full list of every
                        // package inside it. It is signed and attached to the image later.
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
                                "$TRIVY" image --format cyclonedx \
                                "$IMAGE:$TAG" > reports/sbom.cdx.json
                            docker run --rm \
                                -v /var/run/docker.sock:/var/run/docker.sock \
                                -v trivy-cache:/root/.cache/ \
                                "$TRIVY" image --scanners vuln --ignore-unfixed \
                                --severity HIGH,CRITICAL --exit-code 1 \
                                "$IMAGE:$TAG"
                        '''
                    }
                }
                stage('IaC + secret scan: Trivy') {
                    steps {
                        // Scans the repository itself (not the image):
                        //  * IaC: Dockerfile and Kubernetes manifests for insecure settings
                        //  * secrets: API keys, tokens, private keys committed by mistake
                        // Full reports are kept as artifacts. The build fails on any
                        // HIGH/CRITICAL misconfiguration not accepted in .trivyignore.yaml
                        // (each accepted item carries a written justification), or on
                        // any secret at all.
                        // The source is copied into the scanner container with `docker cp`
                        // because Jenkins' workspace is not a path the host Docker can mount.
                        sh '''
                            mkdir -p reports
                            docker rm -f "$SCAN_CTR" 2>/dev/null || true
                            docker create --name "$SCAN_CTR" --entrypoint sh \
                                -v trivy-cache:/root/.cache/ "$TRIVY" -c '
                                    SKIP="--skip-dirs /src/.git --skip-dirs /src/reports"
                                    mkdir -p /out
                                    trivy config $SKIP --format table /src > /out/iac.txt
                                    trivy fs --scanners secret $SKIP --format table /src > /out/secrets.txt
                                    rc=0
                                    trivy config $SKIP --ignorefile /src/.trivyignore.yaml \
                                        --severity HIGH,CRITICAL --exit-code 1 /src || rc=1
                                    trivy fs --scanners secret $SKIP --exit-code 1 /src || rc=1
                                    exit $rc
                                '
                            docker cp ./. "$SCAN_CTR":/src
                            set +e
                            docker start -a "$SCAN_CTR"
                            rc=$?
                            set -e
                            docker cp "$SCAN_CTR":/out/iac.txt reports/iac.txt || true
                            docker cp "$SCAN_CTR":/out/secrets.txt reports/secrets.txt || true
                            exit $rc
                        '''
                    }
                    post {
                        always {
                            sh 'docker rm -f "$SCAN_CTR" || true'
                        }
                    }
                }
            }
            post {
                always {
                    archiveArtifacts artifacts: 'reports/bandit.html, reports/trivy.txt, reports/sbom.cdx.json, reports/iac.txt, reports/secrets.txt', allowEmptyArchive: true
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
                // Then attach the SBOM as a signed attestation, so anyone can later
                // ask "what exactly is inside this image?" and trust the answer.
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

                        cosign attest --yes --key "$COSIGN_KEY" --tlog-upload=false \
                            --type cyclonedx --predicate reports/sbom.cdx.json "$DIGEST_REF"
                        cosign verify-attestation --key cosign/cosign.pub --insecure-ignore-tlog=true \
                            --type cyclonedx "$DIGEST_REF" > reports/sbom-attestation.json
                        echo "SBOM attestation verified for $DIGEST_REF"
                    '''
                }
            }
            post {
                always {
                    archiveArtifacts artifacts: 'reports/image-digest.txt, reports/cosign-verify.json, reports/sbom-attestation.json', allowEmptyArchive: true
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
        failure {
            // Recipients and the Gmail SMTP login live in Jenkins' system settings
            // (Extended E-mail Notification -> Default Recipients), not in Git.
            script { notifyTeam('FAILED') }
        }
        fixed {
            script { notifyTeam('back to normal') }
        }
        always {
            sh '''
                docker logout || true
                docker rmi "$TEST_IMAGE" || true
            '''
        }
    }
}

// Email the team (Default Recipients in Jenkins' email settings). A mail problem
// must never change the build result, so any error is only logged.
def notifyTeam(String state) {
    try {
        emailext(
            to: '$DEFAULT_RECIPIENTS',
            subject: "MediGuard build #${env.BUILD_NUMBER} ${state}",
            body: """MediGuard pipeline build #${env.BUILD_NUMBER}: ${state}.

Result: ${currentBuild.currentResult}
Commit: ${env.GIT_COMMIT ?: 'n/a'}
Console: ${env.BUILD_URL}console
""",
            attachLog: state == 'FAILED'
        )
    } catch (Throwable e) {
        echo "Email not sent: ${e}"
    }
}
