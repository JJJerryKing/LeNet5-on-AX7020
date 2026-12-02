# @file update_desc_ring.tcl
# @brief Update the existing design_1_v2 GPIO connections for the DDR descriptor ring.
# @details Run from the Vivado Tcl console with LeNet5.xpr open; safe to run again.

# @brief Open the target block design and refresh the changed module ports.
set ring_dir [file dirname [file normalize [info script]]]
if {[llength [get_projects -quiet]] == 0} {
    open_project [file join $ring_dir ../../../../LeNet5.xpr]
}
open_bd_design [get_files */design_1_v2.bd]
update_compile_order -fileset sources_1
update_module_reference -verbose [get_ips -all *PL_v2*]

# @brief Match the existing AXI monitor to the top-level interface without USER signals.
foreach channel {AW AR W R B} {
    set_property CONFIG.C_SLOT_0_AXI_${channel}USER_WIDTH 0 [get_bd_cells system_ila_ddr]
}

# @brief Keep result/ready/valid at bits 0..11 and append idle/fault at bits 12/13.
set_property CONFIG.C_GPIO_WIDTH 14 [get_bd_cells axi_gpio_status]
set_property -dict [list CONFIG.NUM_PORTS 5 CONFIG.IN3_WIDTH 1 CONFIG.IN4_WIDTH 1] [get_bd_cells xlconcat_0]
if {[llength [get_bd_nets -quiet -of_objects [get_bd_pins xlconcat_0/In3]]] == 0} {
    connect_bd_net [get_bd_pins PL_v2_0/dma_idle] [get_bd_pins xlconcat_0/In3]
}
if {[llength [get_bd_nets -quiet -of_objects [get_bd_pins xlconcat_0/In4]]] == 0} {
    connect_bd_net [get_bd_pins PL_v2_0/dma_fault] [get_bd_pins xlconcat_0/In4]
}

# @brief Expose the full 32-bit AXI error count at the address used by main.c.
if {[llength [get_bd_cells -quiet axi_gpio_diag]] == 0} {
    create_bd_cell -type ip -vlnv xilinx.com:ip:axi_gpio:2.0 axi_gpio_diag
    set_property -dict [list CONFIG.C_GPIO_WIDTH 32 CONFIG.C_ALL_INPUTS 1] [get_bd_cells axi_gpio_diag]
    set_property CONFIG.NUM_MI 3 [get_bd_cells axi_smc]
    connect_bd_intf_net [get_bd_intf_pins axi_smc/M02_AXI] [get_bd_intf_pins axi_gpio_diag/S_AXI]
    connect_bd_net [get_bd_pins axi_gpio_status/s_axi_aclk] [get_bd_pins axi_gpio_diag/s_axi_aclk]
    connect_bd_net [get_bd_pins axi_gpio_status/s_axi_aresetn] [get_bd_pins axi_gpio_diag/s_axi_aresetn]
    connect_bd_net [get_bd_pins PL_v2_0/axi_err_count] [get_bd_pins axi_gpio_diag/gpio_io_i]
    create_bd_addr_seg -range 0x10000 -offset 0x41220000 \
        [get_bd_addr_spaces processing_system7_0/Data] \
        [get_bd_addr_segs axi_gpio_diag/S_AXI/Reg] SEG_axi_gpio_diag_Reg
}
save_bd_design
