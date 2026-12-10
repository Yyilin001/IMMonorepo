#!/usr/bin/env bash

# Command rate-limiting is owned by the Single-Active Room Core in-memory
# admission controllers. Retain this helper as a compatibility no-op for local
# account and Simulator E2E scripts.
seed_local_admission_pool() {
  :
}
