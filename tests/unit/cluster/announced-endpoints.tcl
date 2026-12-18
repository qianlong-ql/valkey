start_cluster 2 2 {tags {external:skip cluster}} {

    test "RDMA IP override accepts only usable numeric IPs and does not enable RDMA" {
        foreach invalid [list localhost 0.0.0.0 :: ::ffff:0.0.0.0 255.255.255.255 224.0.0.1 ff02::1 \
                              "192.0.2.1 other" "192.0.2.1\t" "192.0.2.1\x00" 192.0.2.1,other 192.0.2.1=other] {
            assert_error "ERR CONFIG SET failed*cluster-announce-rdma-ip*numeric*" {
                R 0 CONFIG SET cluster-announce-rdma-ip $invalid
            }
        }
        test_config_set {R 0} cluster-announce-rdma-ip 192.0.2.1
        assert_equal 192.0.2.1 [dict get [R 0 CONFIG GET cluster-announce-rdma-ip] cluster-announce-rdma-ip]
        assert_equal OK [R 0 CONFIG SET cluster-announce-rdma-ip 2001:db8::1]
        foreach subcommand {SHARDS SLOTS NODES} {
            assert_no_match {*rdma-endpoint*} [R 0 CLUSTER $subcommand]
            assert_no_match {*rdma-port*} [R 0 CLUSTER $subcommand]
        }
        assert_equal OK [R 0 CONFIG SET cluster-announce-rdma-ip ""]
        assert_equal "" [dict get [R 0 CONFIG GET cluster-announce-rdma-ip] cluster-announce-rdma-ip]
    }

    test "Test change cluster-announce-port and cluster-announce-tls-port at runtime" {
        if {$::tls} {
            set baseport [lindex [R 0 config get tls-port] 1]
        } else {
            set baseport [lindex [R 0 config get port] 1]
        }
        set count [expr [llength $::servers] + 1]
        set used_port [find_available_port $baseport $count]

        # We execute CLUSTER SLOTS command to trigger the `debugServerAssertWithInfo` in `clusterCommandSlots` function, ensuring
        # that the cached response is invalidated upon updating any of cluster-announce-tls-port or cluster-announce-port.
        R 0 CLUSTER SLOTS
        R 1 CLUSTER SLOTS

        R 0 config set cluster-announce-tls-port $used_port
        R 0 config set cluster-announce-port $used_port

        assert_match "*:$used_port@*" [R 0 CLUSTER NODES]
        assert_match "*$used_port*" [R 0 CLUSTER SLOTS]
        wait_for_condition 50 100 {
            ([string match "*:$used_port@*" [R 1 CLUSTER NODES]] && [string match "*$used_port*" [R 1 CLUSTER SLOTS]])
        } else {
            fail "Cluster announced port was not propagated via gossip"
        }

        R 0 config set cluster-announce-tls-port 0
        R 0 config set cluster-announce-port 0
        assert_match "*:$baseport@*" [R 0 CLUSTER NODES]
    }

    test "Test change cluster-announce-bus-port at runtime" {
        if {$::tls} {
            set baseport [lindex [R 0 config get tls-port] 1]
        } else {
            set baseport [lindex [R 0 config get port] 1]
        }
        set count [expr [llength $::servers] + 1]
        set used_port [find_available_port $baseport $count]

        # Verify config set cluster-announce-bus-port
        R 0 config set cluster-announce-bus-port $used_port
        assert_match "*@$used_port *" [R 0 CLUSTER NODES]
        wait_for_condition 50 100 {
            [string match "*@$used_port *" [R 1 CLUSTER NODES]]
        } else {
            fail "Cluster announced port was not propagated via gossip"
        }

        # Verify restore default cluster-announce-port
        set base_bus_port [expr $baseport + 10000]
        R 0 config set cluster-announce-bus-port 0
        assert_match "*@$base_bus_port *" [R 0 CLUSTER NODES]
    }

    test "Test change port and tls-port on runtime" {
        if {$::tls} {
            set baseport [lindex [R 0 config get tls-port] 1]
        } else {
            set baseport [lindex [R 0 config get port] 1]
        }
        set count [expr [llength $::servers] + 1]
        set used_port [find_available_port $baseport $count]

        # We execute CLUSTER SLOTS command to trigger the `debugServerAssertWithInfo` in `clusterCommandSlots` function, ensuring
        # that the cached response is invalidated upon updating any of port or tls-port.
        R 0 CLUSTER SLOTS
        R 1 CLUSTER SLOTS

        # Set port or tls-port to ensure changes are consistent across the cluster.
        if {$::tls} {
            R 0 config set tls-port $used_port
        } else {
            R 0 config set port $used_port
        }
        # Make sure changes in myself node's view are consistent.
        assert_match "*:$used_port@*" [R 0 CLUSTER NODES]
        assert_match "*$used_port*" [R 0 CLUSTER SLOTS]
        # Make sure changes in other node's view are consistent.
        wait_for_condition 50 100 {
            [string match "*:$used_port@*" [R 1 CLUSTER NODES]] &&
            [string match "*$used_port*" [R 1 CLUSTER SLOTS]]
        } else {
            fail "Node port was not propagated via gossip"
        }

        # Restore the original configuration item value.
        if {$::tls} {
            R 0 config set tls-port $baseport
        } else {
            R 0 config set port $baseport
        }
    }
}

# Opt in on hosts with a working RDMA listener by setting VALKEY_TEST_RDMA_BIND
# to a local RDMA bind address and building with BUILD_RDMA=yes.
if {[info exists ::env(VALKEY_TEST_RDMA_BIND)]} {
    proc rdma_metadata_matches {observer id keys} {
        set slot_node {}
        foreach range [R $observer CLUSTER SLOTS] {
            set primary [lindex $range 2]
            if {[lindex $primary 2] eq $id} {
                set slot_node [lindex $primary 3]
                break
            }
        }
        set shard_node {}
        foreach shard [R $observer CLUSTER SHARDS] {
            foreach node [dict get $shard nodes] {
                if {[dict get $node id] eq $id} {
                    set shard_node $node
                    break
                }
            }
        }
        if {$shard_node eq {}} {return 0}
        foreach metadata [list $slot_node $shard_node] {
            if {$keys eq {}} {
                if {[dict exists $metadata rdma-endpoint] || [dict exists $metadata rdma-port]} {return 0}
            } else {
                foreach {key value} $keys {
                    if {![dict exists $metadata $key] || [dict get $metadata $key] ne $value} {return 0}
                }
            }
        }
        return 1
    }

    start_cluster 2 0 {tags {external:skip cluster}} {
        test "RDMA topology is added, updated and withdrawn without changing MOVED or nodes.conf" {
            set id [R 0 CLUSTER MYID]
            set base_addr [dict get [cluster_get_node_by_id 1 $id] addr]
            set cluster_ip {}
            foreach shard [R 0 CLUSTER SHARDS] {
                set node [lindex [dict get $shard nodes] 0]
                if {[dict get $node id] eq $id} {set cluster_ip [dict get $node ip]}
            }
            assert {$cluster_ip ne {}}
            set port [find_available_port $::baseport $::portcount]
            set observer_port [find_available_port $::baseport $::portcount]
            set new_port [find_available_port $::baseport $::portcount]
            for {set i 0} {$i < 128} {incr i} {
                set key "rdma-redirect-$i"
                if {[catch {R 1 GET $key} moved] && [string match {MOVED *} $moved]} {break}
            }
            assert_match {MOVED *} $moved

            test_config_set {R 0} rdma-bind $::env(VALKEY_TEST_RDMA_BIND)
            test_config_set {R 0} rdma-port $port
            assert {[rdma_metadata_matches 0 $id [list rdma-endpoint $cluster_ip rdma-port $port]]}
            assert {[rdma_metadata_matches 1 $id {}]}
            assert_equal $base_addr [dict get [cluster_get_node_by_id 1 $id] addr]

            test_config_set {R 1} rdma-bind $::env(VALKEY_TEST_RDMA_BIND)
            test_config_set {R 1} rdma-port $observer_port
            set expected [list rdma-endpoint $cluster_ip rdma-port $port]
            wait_for_condition 100 100 {
                [rdma_metadata_matches 1 $id $expected] &&
                [dict get [cluster_get_node_by_id 1 $id] addr] eq "$base_addr,,rdma-endpoint=$cluster_ip,rdma-port=$port"
            } else {
                fail "Peer did not learn the RDMA listener on the node's cluster IP"
            }

            test_config_set {R 0} cluster-announce-rdma-ip 2001:db8::1
            assert_equal OK [R 0 CONFIG SET rdma-port $new_port]
            set expected [list rdma-endpoint 2001:db8::1 rdma-port $new_port]
            wait_for_condition 100 100 {
                [rdma_metadata_matches 1 $id $expected] &&
                [dict get [cluster_get_node_by_id 1 $id] addr] eq "$base_addr,,rdma-endpoint=2001:db8::1,rdma-port=$new_port"
            } else {
                fail "Peer did not learn the changed RDMA endpoint"
            }
            assert_error $moved {R 1 GET $key}
            assert_equal OK [R 1 CLUSTER SAVECONFIG]
            assert_equal 0 [file_has_pattern [cluster_nodes_conf_path 1] {rdma-endpoint=|rdma-port=}]

            assert_equal OK [R 0 CONFIG SET rdma-port 0]
            foreach subcommand {SHARDS SLOTS NODES} {
                assert_no_match {*rdma-endpoint*} [R 0 CLUSTER $subcommand]
            }
            wait_for_condition 100 100 {
                [rdma_metadata_matches 1 $id {}] && [dict get [cluster_get_node_by_id 1 $id] addr] eq $base_addr
            } else {
                fail "Peer did not withdraw the stopped RDMA listener"
            }
        }
    }
}
