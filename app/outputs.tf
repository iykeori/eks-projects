output "website_url" {
  value = "https://www.iykeori.com"
}

output "load_balancer_hostname" {
  value = kubernetes_service_v1.app.status[0].load_balancer[0].ingress[0].hostname
}
