#!/usr/bin/env python3
"""Check the PostgresNIO snapshot on its own."""

from check_v2_swift_vendors import verify


if __name__ == "__main__":
    verify("postgres-nio")
