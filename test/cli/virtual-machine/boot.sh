# the program in a machine as someone else would start it, with its grants
# in it and its environment on the kernel command line
limen build --target vm-x86_64 --grant env=GREETING env.lmn -o env.elf
timeout 60 qemu-system-x86_64 -M microvm -cpu max -display none -serial stdio -no-reboot -kernel env.elf -append 'GREETING=hello -- one two' < /dev/null
