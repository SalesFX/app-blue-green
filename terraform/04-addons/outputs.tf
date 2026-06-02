output "aws_lbc_role_arn" {
  description = "ARN da IAM role IRSA criada para o AWS Load Balancer Controller."
  value       = aws_iam_role.aws_lbc.arn
}
