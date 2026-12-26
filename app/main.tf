# ================================================================
# Everything that runs INSIDE the cluster
# ================================================================

# Your AWS account ID, looked up at run time so it isn't written in the code
data "aws_caller_identity" "current" {}

locals {
  namespace       = "nest-eks-namespace"
  service_account = "nest-eks-service-account"
  image           = "${data.aws_caller_identity.current.account_id}.dkr.ecr.us-east-1.amazonaws.com/nest:latest" # ARM64 image from Project 6
}

# ---------- 1. Secrets add-on: AWS provider + the Secrets Store CSI driver
# (the AWS chart installs the CSI driver for us as a dependency)
resource "helm_release" "secrets_provider" {
  name       = "secrets-provider-aws"
  repository = "https://aws.github.io/secrets-store-csi-driver-provider-aws"
  chart      = "secrets-store-csi-driver-provider-aws"
  version    = "3.2.0" # pinned: the version tested on 2026-12-11
  namespace  = "kube-system"

  # Let the driver copy the secret into a normal Kubernetes Secret,
  # so we can expose it to the container as an environment variable
  set {
    name  = "secrets-store-csi-driver.syncSecret.enabled"
    value = "true"
  }
}
# ---------- 2. Namespace: a folder for all our app's objects
resource "kubernetes_namespace_v1" "app" {
  metadata {
    name = local.namespace
  }

  # Destroy order matters: the namespace must finish deleting (which waits
  # for the pods to unmount their secrets volume) BEFORE the CSI driver is
  # removed. Without this, both are deleted at once and the namespace hangs.
  depends_on = [helm_release.secrets_provider]
}

# ---------- 3. Service account linked to the IAM role (IRSA)
resource "kubernetes_service_account_v1" "app" {
  metadata {
    name      = local.service_account
    namespace = kubernetes_namespace_v1.app.metadata[0].name
    annotations = {
      "eks.amazonaws.com/role-arn" = local.infra.secrets_role_arn
    }
  }
}

# ---------- 4. Which secret to fetch, and how to expose it
# Pulls "password" out of dev-secrets and syncs it to a Kubernetes
# Secret called nest-db (key DB_PASSWORD)
resource "kubectl_manifest" "secret_provider_class" {
  yaml_body = <<-YAML
    apiVersion: secrets-store.csi.x-k8s.io/v1
    kind: SecretProviderClass
    metadata:
      name: nest-eks-secret-provider-class
      namespace: ${local.namespace}
    spec:
      provider: aws
      parameters:
        objects: |
          - objectName: "dev-secrets"
            objectType: "secretsmanager"
            jmesPath:
              - path: password
                objectAlias: db_password
      secretObjects:
        - secretName: nest-db
          type: Opaque
          data:
            - objectName: db_password
              key: DB_PASSWORD
  YAML

  depends_on = [helm_release.secrets_provider, kubernetes_namespace_v1.app]
}

# ---------- 5. The app: 2 pods running the Nest container
resource "kubernetes_deployment_v1" "app" {
  metadata {
    name      = "nest-eks-deployment"
    namespace = local.namespace
    labels    = { app = "nest-app" }
  }

  spec {
    replicas = 2

    selector {
      match_labels = { app = "nest-app" }
    }

    template {
      metadata {
        labels = { app = "nest-app" }
      }

      spec {
        service_account_name = kubernetes_service_account_v1.app.metadata[0].name

        container {
          name  = "nest-eks-container"
          image = local.image

          port {
            container_port = 80
          }

          # DB password comes from Secrets Manager at runtime
          # (overrides the value baked into the image's .env)
          env {
            name = "DB_PASSWORD"
            value_from {
              secret_key_ref {
                name = "nest-db"
                key  = "DB_PASSWORD"
              }
            }
          }

          # Mounting the CSI volume is what triggers the secret fetch + sync
          volume_mount {
            name       = "secrets-store"
            mount_path = "/mnt/secrets-store"
            read_only  = true
          }

          # Only send traffic once Apache is listening
          readiness_probe {
            tcp_socket {
              port = 80
            }
            initial_delay_seconds = 10
            period_seconds        = 10
          }

          # Restart the container if Apache stops responding
          liveness_probe {
            tcp_socket {
              port = 80
            }
            initial_delay_seconds = 30
            period_seconds        = 20
          }

          resources {
            requests = { cpu = "250m", memory = "512Mi" }
            limits   = { memory = "1Gi" }
          }
        }

        volume {
          name = "secrets-store"
          csi {
            driver    = "secrets-store.csi.k8s.io"
            read_only = true
            volume_attributes = {
              secretProviderClass = "nest-eks-secret-provider-class"
            }
          }
        }
      }
    }
  }

  timeouts {
    create = "10m"
    update = "10m"
  }

  depends_on = [kubectl_manifest.secret_provider_class]
}

# ---------- 6. Internet-facing NLB: HTTPS on 443 -> pods on port 80
resource "kubernetes_service_v1" "app" {
  metadata {
    name      = "nest-eks-service"
    namespace = local.namespace
    annotations = {
      "service.beta.kubernetes.io/aws-load-balancer-type"                              = "nlb"
      "service.beta.kubernetes.io/aws-load-balancer-ssl-cert"                          = local.infra.certificate_arn
      "service.beta.kubernetes.io/aws-load-balancer-ssl-ports"                         = "443"
      "service.beta.kubernetes.io/aws-load-balancer-backend-protocol"                  = "http"
      "service.beta.kubernetes.io/aws-load-balancer-cross-zone-load-balancing-enabled" = "true"
    }
  }

  spec {
    type     = "LoadBalancer"
    selector = { app = "nest-app" }

    port {
      name        = "https"
      port        = 443
      target_port = 80
    }
  }

  depends_on = [kubernetes_deployment_v1.app]
}

# ---------- 7. DNS: www.iykeori.com -> the NLB
data "aws_route53_zone" "main" {
  name         = "iykeori.com"
  private_zone = false
}

resource "aws_route53_record" "www" {
  zone_id         = data.aws_route53_zone.main.zone_id
  name            = "www.iykeori.com"
  type            = "CNAME"
  ttl             = 60
  allow_overwrite = true
  records         = [kubernetes_service_v1.app.status[0].load_balancer[0].ingress[0].hostname]
}
