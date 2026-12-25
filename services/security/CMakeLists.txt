# SPDX-License-Identifier: BSD-2-Clause
# Who may do what. docs/lld/syscall-path.md (Permission) has the design.
kane_swift_module(security-swift MODULE Security LAYER 5
  SOURCES Access.swift Authorize.swift CapabilityRights.swift Changes.swift Credential.swift Limits.swift Privilege.swift
    PrivilegeRules.swift ProcessRules.swift
  IMPORTS foundation-swift C_IMPORTS CFoundation)
