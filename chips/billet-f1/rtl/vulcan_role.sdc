# Bedrock supplies the core and EMIF clocks. Limit CDC exceptions to this role.
set billet_role {*vulcan_role:*}
set billet_ddr "${billet_role}|billet_f1_ddr_bridge:*"

foreach {src dst} {
    link_up_ddr {up_sync[0]}
    fault_ddr   {fault_sync[0]}
    req_toggle  {req_sync[0]}
    ack_toggle  {ack_sync[0]}
} {
    set billet_from [get_keepers -nowarn "${billet_ddr}|${src}"]
    set billet_to [get_keepers -nowarn "${billet_ddr}|${dst}"]
    if {[get_collection_size $billet_from] == 0 || [get_collection_size $billet_to] == 0} {
        error "Missing Billet-F1 DDR synchronizer: $src -> $dst"
    }
    set_false_path -from $billet_from -to $billet_to
}

# DDR payloads use dual-clock M20K mailboxes. Time each port on its own
# clock; the synchronized credit orders the write and read of each slot.

set billet_reset_pins [get_pins -compatibility_mode -nocase -nowarn [list \
    "${billet_role}|control_release\[*\]|clrn" \
    "${billet_ddr}|role_release\[*\]|clrn" \
    "${billet_ddr}|ddr_release\[*\]|clrn" \
    "${billet_ddr}|native_release\[*\]|clrn"]]
if {[get_collection_size $billet_reset_pins] > 0} {
    set_false_path -to $billet_reset_pins
}
