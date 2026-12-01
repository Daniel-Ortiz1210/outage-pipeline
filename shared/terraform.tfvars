# Settings of this account's shared layer (loaded automatically by terraform).
#
# The tenant/environment/owner keys already appear in this account's billing data,
# so they can be activated as cost-allocation tags (each tenant's budget filters on
# `tenant`). In a brand-new account set this to false for the first day: AWS only
# accepts the keys once it has seen them on billed resources (~24 h).
activate_cost_allocation_tags = true
