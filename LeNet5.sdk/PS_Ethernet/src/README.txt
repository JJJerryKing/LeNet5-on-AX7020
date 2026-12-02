LeNet5 DDR descriptor-ring TCP application
---------------------------------------

This is the current AX7020 inference server, not the SDK echo-server example.
TCP endpoint: 10.4.162.19:6001. UART statistics: 115200 baud.
Input: RGB8, little-endian u32 width and height, then RGB888 bytes.
Output: one binary class byte. The application does not echo input data.

main.c configures the frame and publishes the DDR ring producer index.
ethernet.c owns pbuf chains and releases them after PL completion.
lscript.ld reserves the non-cacheable descriptor section at 0x3FF00000.
platform*.c and supporting headers provide the SDK platform/timer services.

Use the local lwip141_v2_1 repository and regenerate the matching BSP.
Never combine an old bitstream with a new ELF.
See the repository README.md, docs/acceptance.md and the preprocessing_v2 README
for reproducible builds, GPIO layout, statistics and user-run board acceptance.
