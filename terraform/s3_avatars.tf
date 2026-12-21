# receiving AWS Account ID dynamicly, to not hardcode in Git
data "aws_caller_identity" "current" {}

# 1. Private S3-bucket for avatars
resource "aws_s3_bucket" "avatars" {
  bucket = "${var.project_name}-avatars-${data.aws_caller_identity.current.account_id}"

  tags = {
    Name    = "${var.project_name}-avatars"
    Purpose = "User profile avatars served via presigned URLs"
  }
}

# Full restriction public access
resource "aws_s3_bucket_public_access_block" "avatars" {
  bucket = aws_s3_bucket.avatars.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# disabling old ACL (AWS best practice)
resource "aws_s3_bucket_ownership_controls" "avatars" {
  bucket = aws_s3_bucket.avatars.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# encrypt data (SSE-S3)
resource "aws_s3_bucket_server_side_encryption_configuration" "avatars" {
  bucket = aws_s3_bucket.avatars.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# removing not finished uploads after 7 days, to not collect old files
resource "aws_s3_bucket_lifecycle_configuration" "avatars" {
  bucket = aws_s3_bucket.avatars.id

  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

# 2. IAM Role + Instance Profile for App EC2
resource "aws_iam_role" "app_ec2" {
  name        = "${var.project_name}-app-ec2-role"
  description = "IAM role for App EC2 to manage user avatars in private S3 bucket"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "ec2.amazonaws.com"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })

  tags = {
    Name = "${var.project_name}-app-ec2-role"
  }
}

# Least privileges: access only for objects avatars
resource "aws_iam_role_policy" "app_ec2_s3_avatars" {
  name = "${var.project_name}-s3-avatars-policy"
  role = aws_iam_role.app_ec2.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "ManageAvatarObjects"
        Effect = "Allow"
        Action = [
          "s3:PutObject",
          "s3:GetObject",
          "s3:DeleteObject"
        ]
        Resource = "${aws_s3_bucket.avatars.arn}/*"
      }
    ]
  })
}

resource "aws_iam_instance_profile" "app_ec2" {
  name = "${var.project_name}-app-ec2-profile"
  role = aws_iam_role.app_ec2.name

  tags = {
    Name = "${var.project_name}-app-ec2-profile"
  }
}