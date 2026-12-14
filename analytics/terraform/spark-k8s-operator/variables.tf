variable "name" {
  description = "Name of the VPC and EKS Cluster"
  default     = "spark-on-eks"
  type        = string
}

variable "region" {
  description = "Region"
  type        = string
  default     = "us-west-2"
}

variable "eks_cluster_version" {
  description = "EKS Cluster version"
  default     = "1.36"
  type        = string
}

# VPC
variable "vpc_cidr" {
  description = "VPC CIDR. This should be a valid private (RFC 1918) CIDR range"
  default     = "10.1.0.0/16"
  type        = string
}

# RFC6598 range 100.64.0.0/10
# Note you can only /16 range to VPC. You can add multiples of /16 if required
variable "secondary_cidr_blocks" {
  description = "Secondary CIDR blocks to be attached to VPC"
  default     = ["100.64.0.0/16"]
  type        = list(string)
}

# How many AZs to span (2..4)
variable "az_count" {
  description = "Number of Availability Zones (2-4)"
  type        = number
  default     = 3

  validation {
    condition     = var.az_count >= 2 && var.az_count <= 4
    error_message = "AZ count must be between 2 and 4"
  }
}

# Enable this for fully private clusters
variable "enable_vpc_endpoints" {
  description = "Enable VPC Endpoints"
  default     = false
  type        = bool
}

variable "enable_amazon_prometheus" {
  description = "Enable AWS Managed Prometheus service"
  type        = bool
  default     = true
}

variable "enable_yunikorn" {
  default     = false
  description = "Enable Apache YuniKorn Scheduler"
  type        = bool
}

variable "enable_jupyterhub" {
  default     = true
  description = "Enable Jupyter Hub"
  type        = bool
}

variable "kms_key_admin_roles" {
  description = "list of role ARNs to add to the KMS policy"
  type        = list(string)
  default     = []
}

variable "spark_benchmark_ssd_min_size" {
  description = "Minimum size for nodegroup of c5d 12xlarge instances to run data generation for Spark benchmark"
  type        = number
  default     = 0
}

variable "spark_benchmark_ssd_desired_size" {
  description = "Desired size for nodegroup of c5d 12xlarge instances to run data generation for Spark benchmark"
  type        = number
  default     = 0
}

variable "enable_raydata" {
  description = "Enable Ray Data Spark logs processing with Iceberg"
  type        = bool
  default     = false
}

variable "enable_spark_history_server" {
  description = "Enable Spark History Server"
  type        = bool
  default     = true
}

variable "enable_spark_history_mcp" {
  description = "Enable Spark History MCP Server for AI agent integration"
  type        = bool
  default     = true
}

variable "enable_celeborn" {
  description = "Enable Apache Celeborn Remote Shuffle Service"
  type        = bool
  default     = true
}
variable "enable_kafka_lab" {
  description = "Enable the Apache Kafka lab. When true, Terraform installs the Strimzi Cluster Operator into the 'kafka' namespace and creates the 'kafka-gp3' StorageClass. The dedicated Kafka Karpenter NodePool ('nodepool-kafka.yaml') is applied regardless — it is inert without Kafka pods."
  type        = bool
  default     = true
}

variable "strimzi_operator_version" {
  description = "Strimzi Cluster Operator Helm chart version. Must be compatible with the Kafka version declared in analytics/kafka/kafka-cluster.yaml. Strimzi 1.1.0 supports Apache Kafka 4.2.x and 4.3.0 via the v1 CRD API."
  type        = string
  default     = "1.1.0"
}
variable "enable_clickhouse_lab" {
  description = "Enable the Apache ClickHouse lab. When true, Terraform installs the Altinity ClickHouse Operator into the 'clickhouse' namespace and creates the 'clickhouse-gp3' StorageClass. The dedicated ClickHouse Karpenter NodePool ('nodepool-clickhouse.yaml') is applied regardless — it is inert without ClickHouse pods."
  type        = bool
  default     = true
}
variable "altinity_operator_version" {
  description = "Altinity ClickHouse Operator Helm chart version. Pinned to 0.24.5 — later 0.27.x versions had watch-event reliability issues on this Auto Mode cluster during earlier testing. Bump once upstream re-verifies against Auto Mode."
  type        = string
  default     = "0.24.5"
}
