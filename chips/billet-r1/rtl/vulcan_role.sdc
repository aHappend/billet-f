# Bedrock supplies the Role and native DDR clocks. Payloads use dual-clock
# RAM ports; only the held ownership and link flags cross as register data.
set billet_role {*vulcan_role:*}
set billet_scan "${billet_role}|billet_r1_scan:*"
foreach {src dst period} {
    link_up_ddr {up_sync[0]}       10.000
    fault_ddr   {fault_sync[0]}    10.000
    wr_ack      {wr_ack_sync[0]}   10.000
    wr_req      {wr_req_sync[0]}    3.750
    {bank_ack[0]} {bank_ack_meta[0]} 10.000
    {bank_ack[1]} {bank_ack_meta[1]} 10.000
    {bank_req[0]} {bank_req_meta[0]}  3.750
    {bank_req[1]} {bank_req_meta[1]}  3.750
} {
    set billet_from [get_keepers -nowarn "${billet_scan}|${src}"]
    set billet_to [get_keepers -nowarn "${billet_scan}|${dst}"]
    if {[get_collection_size $billet_from] == 0 || [get_collection_size $billet_to] == 0} {
        error "Missing Billet-R1 DDR synchronizer: $src -> $dst"
    }
    set_false_path -from $billet_from -to $billet_to
    set_net_delay -max $period -from $billet_from -to $billet_to
}

set billet_reset_pins [get_pins -compatibility_mode -nocase -nowarn [list \
    "${billet_role}|control_release\[*\]|clrn" \
    "${billet_scan}|role_release\[*\]|clrn" \
    "${billet_scan}|ddr_release\[*\]|clrn" \
    "${billet_scan}|native_release\[*\]|clrn"]]
if {[get_collection_size $billet_reset_pins] > 0} {
    set_false_path -to $billet_reset_pins
}
