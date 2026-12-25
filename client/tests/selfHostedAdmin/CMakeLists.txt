add_executable(test_admin_self_hosted_export
    testAdminSelfHostedExport.cpp
)

target_link_libraries(test_admin_self_hosted_export PRIVATE
    Qt6::Test
    test_common
)

add_executable(test_self_hosted_server_setup
    testSelfHostedServerSetup.cpp
)

target_link_libraries(test_self_hosted_server_setup PRIVATE
    Qt6::Test
    test_common
)

add_executable(test_multiple_exports
    testMultipleExports.cpp
)

target_link_libraries(test_multiple_exports PRIVATE
    Qt6::Test
    test_common
)

# CoCo: DNS tunnel container with real traffic (docs/plans/D1-dns-tunnel.md)
add_executable(test_dnstt_tunnel
    testDnsttTunnel.cpp
)

target_link_libraries(test_dnstt_tunnel PRIVATE
    Qt6::Test
    test_common
)

# CoCo: every VPN container with real traffic
add_executable(test_tunnel_traffic
    testTunnelTraffic.cpp
)

target_link_libraries(test_tunnel_traffic PRIVATE
    Qt6::Test
    test_common
)

add_test(NAME AdminSelfHostedExportTest COMMAND test_admin_self_hosted_export)
add_test(NAME SelfHostedServerSetupTest COMMAND test_self_hosted_server_setup)
add_test(NAME MultipleExportsTest COMMAND test_multiple_exports)
add_test(NAME DnsttTunnelTest COMMAND test_dnstt_tunnel)
add_test(NAME TunnelTrafficTest COMMAND test_tunnel_traffic)
