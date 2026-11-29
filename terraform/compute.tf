resource "aws_launch_template" "trailnest" {
  name_prefix   = "trailnest-app-"
  image_id      = data.aws_ami.ubuntu.id
  instance_type = var.app_instance_type

  # No key_name here on purpose — these instances have no SSH access at all
  # (see security_groups.tf). Administrative access is SSM Session Manager.

  iam_instance_profile {
    name = aws_iam_instance_profile.app.name
  }

  vpc_security_group_ids = [aws_security_group.app.id]

  block_device_mappings {
    device_name = "/dev/sda1"
    ebs {
      volume_size           = var.root_volume_size
      volume_type           = "gp3"
      delete_on_termination = true
    }
  }

  user_data = base64encode(templatefile("${path.module}/templates/user_data.sh.tftpl", {
    aws_region         = var.aws_region
    rds_endpoint       = aws_db_instance.trailnest.address
    db_username        = var.db_username
    db_name            = var.db_name
    alb_dns_name       = aws_lb.trailnest.dns_name
    dockerhub_username = var.dockerhub_username
  }))

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "trailnest-app", Project = "trailnest" }
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_autoscaling_group" "trailnest" {
  name                = "trailnest-asg"
  vpc_zone_identifier = [aws_subnet.private_a.id, aws_subnet.private_b.id]

  # min=2 keeps one instance per AZ at all times; max=4 is the ceiling the
  # CPU target-tracking policy below may scale out to under load.
  min_size         = 2
  max_size         = 4
  desired_capacity = var.asg_desired_capacity

  # Same warm-up as the health-check grace period: a booting instance's CPU
  # is ignored by the scaling policy until it is actually serving.
  default_instance_warmup = 420

  launch_template {
    id      = aws_launch_template.trailnest.id
    version = "$Latest"
  }

  target_group_arns = [
    aws_lb_target_group.frontend.arn,
    aws_lb_target_group.backend.arn,
  ]

  health_check_type         = "ELB"
  health_check_grace_period = 420 # observed: docker install + AWS CLI install + 2 image pulls
  # + RDS schema/seed load routinely takes 4-6 min on a t3.small; 180s was
  # cutting instances off mid-boot and triggering unnecessary replacement.

  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 50
      instance_warmup        = 420 # match health_check_grace_period above
    }
  }

  tag {
    key                 = "Name"
    value               = "trailnest-app"
    propagate_at_launch = true
  }
  tag {
    key                 = "Project"
    value               = "trailnest"
    propagate_at_launch = true
  }

  # The scaling policy owns desired_capacity after creation. Without this,
  # every `terraform apply` would reset a scaled-out ASG back to 2.
  lifecycle {
    ignore_changes = [desired_capacity]
  }
}

# Auto scaling: AWS adds instances when the ASG's average CPU stays above 50%
# and removes them (never below min_size) when it falls. Target tracking
# creates and manages its own CloudWatch alarms.
resource "aws_autoscaling_policy" "cpu_target" {
  name                   = "trailnest-cpu-50"
  autoscaling_group_name = aws_autoscaling_group.trailnest.name
  policy_type            = "TargetTrackingScaling"

  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ASGAverageCPUUtilization"
    }
    target_value = 50
  }
}
