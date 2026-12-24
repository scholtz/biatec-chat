#!/usr/bin/env bash
# TEST-034 (BCHAT-051) Expected: the platform admin sign-in is not served on a tenant host. Fails while the finding is open.
TEST_ID=$(basename "$0" .sh); source "$(dirname "$0")/lib.sh"
dotnet_case BCHAT-051 'the_platform_admin_sign_in_is_not_served_on_a_customer_tenant_host' 'the platform admin sign-in is not served on a tenant host'
