# Sockets for a PowerPC program (core/thunks/network.cpp): none, as on a Mac with
# no network. socket fails with ENETDOWN (50), a call on a descriptor with
# ENOTSOCK (38), and a host lookup finds nothing, while inet_addr gives the
# address in network order, which is this guest's own. The errno word is read
# through __error.
        .text
        .globl start
start:
        stwu 1, -96(1)

        li 3, 2
        li 4, 1
        li 5, 0
        bl _socket
        mr 31, 3
        bl ___error
        lwz 5, 0(3)
        mr 4, 31
        lis 3, str_socket@ha
        addi 3, 3, str_socket@l
        bl _printf

        li 3, 3
        li 4, 0
        li 5, 0
        bl _connect
        mr 31, 3
        bl ___error
        lwz 5, 0(3)
        mr 4, 31
        lis 3, str_connect@ha
        addi 3, 3, str_connect@l
        bl _printf

        lis 3, str_host@ha
        addi 3, 3, str_host@l
        bl _gethostbyname
        mr 4, 3
        lis 3, str_lookup@ha
        addi 3, 3, str_lookup@l
        bl _printf

        lis 3, str_address@ha
        addi 3, 3, str_address@l
        bl _inet_addr
        mr 4, 3
        lis 3, str_inet@ha
        addi 3, 3, str_inet@l
        bl _printf

        lis 3, str_done@ha
        addi 3, 3, str_done@l
        bl _puts

        li 3, 0
        bl _exit

        .data
str_socket:
        .asciz "socket=%d errno=%d\n"
str_connect:
        .asciz "connect=%d errno=%d\n"
str_host:
        .asciz "localhost"
str_lookup:
        .asciz "gethostbyname=%d\n"
str_address:
        .asciz "1.2.3.4"
str_inet:
        .asciz "inet_addr=%08x\n"
str_done:
        .asciz "ppc network done"
