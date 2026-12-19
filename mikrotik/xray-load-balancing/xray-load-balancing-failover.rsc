# XRAY Load Balancing / Failover - RouterOS 7
# Edit the SETTINGS below, upload this .rsc to Files, then run:
# /import file-name=xray-load-balancing-failover.rsc verbose=yes dry-run
# /import file-name=xray-load-balancing-failover.rsc verbose=yes
#
# Prerequisites: working tunnel, reachable Xray TCP service, WAN routing.
# This installer does not create the GRE/EoIP tunnel or change IP routing.
# Each destination uses the same backendPort. Add/remove/disable IPv4 hosts
# later in IP > Firewall > Address Lists > XRAY-BACKENDS.

{
    # ======================== SETTINGS ========================
    :local backendIP "192.0.2.10";
    :local backendPort 80;
    :local frontendPort $backendPort;
    :local tunnelLocalIP "10.10.10.2";
    :local tunnelPeerIP "10.10.10.1";
    :local tunnelInterface "auto";
    :local wanInterface "ether1";
    # ==========================================================

    :local listName "XRAY-BACKENDS";
    :local scriptName "XRAY-LB-sync";
    :local dispatchTag "XRAY-LB dispatcher";
    :local sourceTag "XRAY-LB pool srcnat";
    :local targetTag "XRAY-LB managed target";
    :local probeTag ("XRAY-LB managed TCP/" . $backendPort);
    :local chainA "XRAY-LB-A";
    :local chainB "XRAY-LB-B";

    # Reimporting an installed configuration is a no-op, preserving the pool.
    :if (([:len [/ip/firewall/nat/find where comment=$dispatchTag]] = 1) and ([:len [/system/script/find where name=$scriptName]] = 1) and ([:len [/system/scheduler/find where name=$scriptName]] = 1)) do={
        :put "XRAY-LB is already installed. Manage the XRAY-BACKENDS address list.";
    } else={

        # Validate settings and reserve names before making any change.
        :foreach ipValue in=($backendIP,$tunnelLocalIP,$tunnelPeerIP) do={
            :if (([:typeof [:toip $ipValue]] != "ip") or ([:tostr [:toip $ipValue]] != $ipValue)) do={ :error ("Invalid IPv4 address: " . $ipValue); }
        }
        :if (($backendPort < 1) or ($backendPort > 65535) or ($frontendPort < 1) or ($frontendPort > 65535)) do={ :error "Ports must be between 1 and 65535"; }
        :if (($backendIP = $tunnelLocalIP) or ($backendIP = $tunnelPeerIP) or ($tunnelLocalIP = $tunnelPeerIP)) do={ :error "Backend, local tunnel and peer addresses must be different"; }
        :if ([:len [/interface/find where name=$wanInterface]] != 1) do={ :error ("WAN interface not found: " . $wanInterface); }

        :local localMatches 0;
        :local detectedTunnel "";
        :foreach addressID in=[/ip/address/find where !disabled and !invalid] do={
            :local configured [:tostr [/ip/address/get $addressID address]];
            :local slash [:find $configured "/"];
            :if ([:pick $configured 0 $slash] = $tunnelLocalIP) do={
                :local configuredInterface [/ip/address/get $addressID interface];
                :if (($tunnelInterface = "auto") or ($tunnelInterface = $configuredInterface)) do={
                    :set localMatches ($localMatches + 1);
                    :set detectedTunnel $configuredInterface;
                }
            }
        }
        :if ($localMatches != 1) do={ :error "Tunnel local IP must exist on exactly one selected interface"; }
        :set tunnelInterface $detectedTunnel;
        :if ($tunnelInterface = $wanInterface) do={ :error "Tunnel and WAN interfaces must differ"; }
        :if ([:len [/interface/find where name=$tunnelInterface and running]] != 1) do={ :error ("Tunnel interface is not running: " . $tunnelInterface); }

        :if (([:len [/ip/firewall/address-list/find where list=$listName]] > 0) or ([:len [/ip/firewall/nat/find where comment~"^XRAY-LB" or chain=$chainA or chain=$chainB]] > 0) or ([:len [/ip/firewall/filter/find where comment~"^XRAY-LB filter"]] > 0) or ([:len [/tool/netwatch/find where name~"^XRAY-HEALTH-"]] > 0) or ([:len [/system/script/find where name=$scriptName]] > 0) or ([:len [/system/scheduler/find where name=$scriptName]] > 0)) do={
            :error "XRAY-LB reserved objects already exist. Inspect them before importing again.";
        }

        # Remember rule anchors. Managed rules are narrow and go before existing
        # rules; existing rules remain available for other traffic and rollback.
        :local firstSource [:pick [/ip/firewall/nat/find where chain=srcnat] 0];
        :local firstDest [:pick [/ip/firewall/nat/find where chain=dstnat] 0];
        :local firstForward [:pick [/ip/firewall/filter/find where chain=forward] 0];

        :onerror installError in={
            /ip/firewall/address-list/add list=$listName address=$backendIP comment="Xray Core backend";
            /tool/netwatch/add name=("XRAY-HEALTH-" . $backendIP) comment=$probeTag host=$backendIP type=tcp-conn port=$backendPort interval=3s timeout=2s thr-tcp-conn-time=2s start-delay=1s startup-delay=1s;
            :local probe [:pick [/tool/netwatch/find where comment=$probeTag and host=$backendIP] 0];

            # A healthy initial backend is required before activating forwarding.
            :local healthTries 0;
            :local initialReady false;
            :while (($initialReady = false) and ($healthTries < 20)) do={
                :if (([/tool/netwatch/get $probe status] = "up") and ([/tool/netwatch/get $probe done-tests] >= 2)) do={ :set initialReady true; }
                :if ($initialReady = false) do={ :delay 1s; }
                :set healthTries ($healthTries + 1);
            }
            :if ($initialReady = false) do={ :error ("Initial TCP backend is unreachable: " . $backendIP . ":" . $backendPort); }

            # Prepare both NAT and forward rules before activating the dispatcher.
            /ip/firewall/nat/add chain=$chainA action=dst-nat protocol=tcp to-addresses=$backendIP to-ports=$backendPort per-connection-classifier=both-addresses-and-ports:1/0 comment=$targetTag;
            /ip/firewall/nat/add chain=dstnat action=jump jump-target=$chainA protocol=tcp src-address=$tunnelPeerIP dst-address=$tunnelLocalIP in-interface=$tunnelInterface dst-port=$frontendPort disabled=yes comment=$dispatchTag;
            /ip/firewall/nat/add chain=srcnat action=masquerade protocol=tcp src-address=$tunnelPeerIP dst-address-list=$listName out-interface=$wanInterface dst-port=$backendPort disabled=yes comment=$sourceTag;
            :local newSource [:pick [/ip/firewall/nat/find where comment=$sourceTag] 0];
            :local newDispatch [:pick [/ip/firewall/nat/find where comment=$dispatchTag] 0];
            :if ([:typeof $firstSource] = "id") do={ /ip/firewall/nat/move $newSource $firstSource; }
            :if ([:typeof $firstDest] = "id") do={ /ip/firewall/nat/move $newDispatch $firstDest; }

            # New flows use the editable list; established flows remain valid even
            # when a backend is removed from the list and drains naturally.
            /ip/firewall/filter/add chain=forward action=accept connection-state=new connection-nat-state=dstnat protocol=tcp src-address=$tunnelPeerIP dst-address-list=$listName in-interface=$tunnelInterface out-interface=$wanInterface dst-port=$backendPort disabled=yes comment="XRAY-LB filter new";
            /ip/firewall/filter/add chain=forward action=accept connection-state=established connection-nat-state=dstnat protocol=tcp src-address=$tunnelPeerIP in-interface=$tunnelInterface out-interface=$wanInterface dst-port=$backendPort disabled=yes comment="XRAY-LB filter established outbound";
            /ip/firewall/filter/add chain=forward action=accept connection-state=established connection-nat-state=dstnat protocol=tcp dst-address=$tunnelPeerIP in-interface=$wanInterface out-interface=$tunnelInterface src-port=$backendPort disabled=yes comment="XRAY-LB filter established return";
            /ip/firewall/filter/add chain=forward action=accept connection-state=related connection-nat-state=dstnat protocol=icmp in-interface=$tunnelInterface out-interface=$wanInterface disabled=yes comment="XRAY-LB filter related ICMP outbound";
            /ip/firewall/filter/add chain=forward action=accept connection-state=related connection-nat-state=dstnat protocol=icmp in-interface=$wanInterface out-interface=$tunnelInterface disabled=yes comment="XRAY-LB filter related ICMP return";
            :local newFilters [/ip/firewall/filter/find where comment~"^XRAY-LB filter"];
            :if ([:typeof $firstForward] = "id") do={
                :foreach rule in=$newFilters do={ /ip/firewall/filter/move $rule $firstForward; }
            }

            # The scheduled script reads the common backend port from our source
            # NAT rule, so changing the settings above configures every component.
            /system/script/add name=$scriptName policy=read,write,test comment="Reconcile Xray address list and TCP health" source={
                :if ([/system/script/job/print count-only as-value where script=[:jobname]] > 1) do={ :return true; }
                :local listName "XRAY-BACKENDS";
                :local dispatchTag "XRAY-LB dispatcher";
                :local targetTag "XRAY-LB managed target";
                :local chainA "XRAY-LB-A";
                :local chainB "XRAY-LB-B";
                :local desired [:toarray ""];
                :local healthy [:toarray ""];
                :local sourceRule [/ip/firewall/nat/find where comment="XRAY-LB pool srcnat"];
                :if ([:len $sourceRule] != 1) do={ :error "XRAY-LB: source NAT configuration missing"; }
                :local servicePort [:tonum [:tostr [/ip/firewall/nat/get [:pick $sourceRule 0] dst-port]]];
                :if (([:typeof $servicePort] != "num") or ($servicePort < 1) or ($servicePort > 65535)) do={ :error "XRAY-LB: invalid backend port"; }
                :local probeTag ("XRAY-LB managed TCP/" . $servicePort);

                :foreach entry in=[/ip/firewall/address-list/find where list=$listName and !disabled and !dynamic] do={
                    :local address [:tostr [/ip/firewall/address-list/get $entry address]];
                    :if (([:typeof [:toip $address]] = "ip") and ([:tostr [:toip $address]] = $address)) do={ :set ($desired->$address) true; }
                }
                :local dispatch [/ip/firewall/nat/find where comment=$dispatchTag];
                :if ([:len $dispatch] != 1) do={ :error "XRAY-LB: expected exactly one dispatcher"; }
                :set dispatch [:pick $dispatch 0];
                :local activeChain [/ip/firewall/nat/get $dispatch jump-target];
                :if (($activeChain != $chainA) and ($activeChain != $chainB)) do={ :error "XRAY-LB: invalid active chain"; }
                :local standbyChain $chainA;
                :if ($activeChain = $chainA) do={ :set standbyChain $chainB; }
                :local activeRules [/ip/firewall/nat/find where chain=$activeChain and comment=$targetTag and !disabled and !invalid];
                :local activeTargets [:toarray ""];
                :foreach rule in=$activeRules do={
                    :local address [:tostr [/ip/firewall/nat/get $rule to-addresses]];
                    :set ($activeTargets->$address) true;
                }

                # Reconcile the probes from the address list. Netwatch chooses
                # the source address using the route to each backend.
                :foreach address,unused in=$desired do={
                    :local probes [/tool/netwatch/find where comment=$probeTag and host=$address];
                    :if ([:len $probes] = 0) do={
                        /tool/netwatch/add name=("XRAY-HEALTH-" . $address) comment=$probeTag host=$address type=tcp-conn port=$servicePort interval=3s timeout=2s thr-tcp-conn-time=2s start-delay=1s startup-delay=1s;
                        :log info ("XRAY-LB: added probe for " . $address . ":" . $servicePort);
                    }
                    :if ([:len $probes] > 1) do={ :error ("XRAY-LB: duplicate managed probe for " . $address); }
                }
                :foreach probe in=[/tool/netwatch/find where comment=$probeTag] do={
                    :local address [:tostr [/tool/netwatch/get $probe host]];
                    :if ([:typeof ($desired->$address)] != "bool") do={
                        /tool/netwatch/remove $probe;
                        :log info ("XRAY-LB: removed probe for " . $address);
                    }
                }

                # Remove failed members immediately; require six continuous
                # healthy seconds before a new or returning member joins.
                :local today [/system/clock/get date];
                :local nowTime [:totime [/system/clock/get time]];
                :foreach address,unused in=$desired do={
                    :local probes [/tool/netwatch/find where comment=$probeTag and host=$address and !disabled];
                    :if ([:len $probes] = 1) do={
                        :local probe [:pick $probes 0];
                        :if (([/tool/netwatch/get $probe status] = "up") and ([/tool/netwatch/get $probe port] = $servicePort)) do={
                            :local since [/tool/netwatch/get $probe since];
                            :local age ($nowTime - [:totime [:pick $since 11 19]]);
                            :if ([:pick $since 0 10] != $today) do={ :set age ($age + 1d); }
                            :if (($age >= 6s) or ([:typeof ($activeTargets->$address)] = "bool")) do={ :set ($healthy->$address) true; }
                        }
                    }
                }
                :local memberCount [:len $healthy];
                # With no healthy backend, retain the last complete chain. The
                # next healthy member automatically restores service routing.
                :if ($memberCount = 0) do={ :return true; }
                :local expected [:toarray ""];
                :local index ($memberCount - 1);
                :local members "";
                :foreach address,unused in=$healthy do={
                    :set ($expected->$address) ("both-addresses-and-ports:" . $memberCount . "/" . $index);
                    :set members ($members . " " . $address);
                    :set index ($index - 1);
                }
                :local needsBuild ([:len $activeRules] != $memberCount);
                :foreach rule in=$activeRules do={
                    :local address [:tostr [/ip/firewall/nat/get $rule to-addresses]];
                    :local classifier [:tostr [/ip/firewall/nat/get $rule per-connection-classifier]];
                    :local port [:tonum [:tostr [/ip/firewall/nat/get $rule to-ports]]];
                    :if (([:typeof ($expected->$address)] != "str") or ($classifier != ($expected->$address)) or ($port != $servicePort)) do={ :set needsBuild true; }
                }
                :if ($needsBuild = false) do={ :return true; }

                # Build and validate the inactive chain before switching the jump.
                # Never flush connection tracking: existing TCP mappings survive.
                :local stale [/ip/firewall/nat/find where chain=$standbyChain];
                :foreach rule in=$stale do={
                    :if ([/ip/firewall/nat/get $rule comment] != $targetTag) do={ :error "XRAY-LB: unexpected rule in standby chain"; }
                }
                :if ([:len $stale] > 0) do={ /ip/firewall/nat/remove $stale; }
                :foreach address,classifier in=$expected do={
                    /ip/firewall/nat/add chain=$standbyChain action=dst-nat protocol=tcp to-addresses=$address to-ports=$servicePort per-connection-classifier=$classifier comment=$targetTag;
                }
                :local readyCount 0;
                :local readyAttempts 0;
                :while (($readyCount != $memberCount) and ($readyAttempts < 15)) do={
                    :set readyCount [:len [/ip/firewall/nat/find where chain=$standbyChain and comment=$targetTag and !disabled and !invalid]];
                    :if ($readyCount != $memberCount) do={ :delay 200ms; }
                    :set readyAttempts ($readyAttempts + 1);
                }
                :if ($readyCount != $memberCount) do={ :error "XRAY-LB: incomplete standby chain"; }
                /ip/firewall/nat/set $dispatch jump-target=$standbyChain;
                :log info ("XRAY-LB: active pool (" . $memberCount . ")" . $members);
            };

            /system/scheduler/add name=$scriptName interval=3s start-time=startup on-event=$scriptName policy=read,write,test disabled=yes comment="Reconcile Xray backend pool every 3 seconds";

            # Enable only the new source NAT and firewall rules, then the scheduler
            # and dispatcher last. Prior configuration is never removed.
            /ip/firewall/nat/enable $newSource;
            /ip/firewall/filter/enable $newFilters;
            :delay 1s;
            :if ([:len [/ip/firewall/nat/find where chain=$chainA and comment=$targetTag and !disabled and !invalid]] != 1) do={ :error "Initial NAT chain is not ready"; }
            :if (([/ip/firewall/nat/get $newSource disabled] = true) or ([/ip/firewall/nat/get $newSource invalid] = true)) do={ :error "Source NAT activation failed"; }
            :if ([:len [/ip/firewall/filter/find where comment~"^XRAY-LB filter" and !disabled and !invalid]] != 5) do={ :error "Forward policy activation failed"; }
            /system/scheduler/enable [find where name=$scriptName];
            /ip/firewall/nat/enable $newDispatch;
            :delay 1s;
            :if (([/ip/firewall/nat/get $newDispatch disabled] = true) or ([/ip/firewall/nat/get $newDispatch invalid] = true)) do={ :error "Dispatcher activation failed"; }
            :log info ("XRAY-LB: installed for " . $tunnelInterface . " " . $tunnelLocalIP . ":" . $frontendPort . " -> " . $backendIP . ":" . $backendPort);
            :put ("XRAY-LB installed. Initial backend: " . $backendIP . ":" . $backendPort);
            :put "Manage IP > Firewall > Address Lists > XRAY-BACKENDS.";
        } do={
            # Roll back only names reserved and created by this installation.
            :local jobs [/system/scheduler/find where name=$scriptName];
            :if ([:len $jobs] > 0) do={ /system/scheduler/disable $jobs; }
            :local jump [/ip/firewall/nat/find where comment=$dispatchTag];
            :if ([:len $jump] > 0) do={ /ip/firewall/nat/disable $jump; }
            :delay 1s;
            :local natRules [/ip/firewall/nat/find where comment=$sourceTag or comment=$dispatchTag or (comment=$targetTag and (chain=$chainA or chain=$chainB))];
            :if ([:len $natRules] > 0) do={ /ip/firewall/nat/remove $natRules; }
            :local filterRules [/ip/firewall/filter/find where comment~"^XRAY-LB filter"];
            :if ([:len $filterRules] > 0) do={ /ip/firewall/filter/remove $filterRules; }
            :local probes [/tool/netwatch/find where comment=$probeTag];
            :if ([:len $probes] > 0) do={ /tool/netwatch/remove $probes; }
            :if ([:len $jobs] > 0) do={ /system/scheduler/remove $jobs; }
            :local script [/system/script/find where name=$scriptName];
            :if ([:len $script] > 0) do={ /system/script/remove $script; }
            :local members [/ip/firewall/address-list/find where list=$listName];
            :if ([:len $members] > 0) do={ /ip/firewall/address-list/remove $members; }
            :log error ("XRAY-LB: installer rollback: " . $installError);
            :error ("XRAY-LB installation failed and staged configuration was removed: " . $installError);
        }
    }
}
