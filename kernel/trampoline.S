        #
        # low-level code to handle traps from user space into
        # the kernel, and returns from kernel to user.
        #
        # the kernel maps the page holding this code
        # at the same virtual address (TRAMPOLINE)
        # in user and kernel space so that it continues
        # to work when it switches page tables.
        # kernel.ld causes this code to start at 
        # a page boundary.
        #

#include "riscv.h"
#include "memlayout.h"

        # 汇编器默认把代码放进 .text 段，trampsec 是一个自定义的段名（在目标文件里是一个独立的输入段），
        # 它之后直到文件结束的所有代码都归入 trampsec 段。蹦床页代码单独一个段是因为：链接器只能按“段”
        # 摆放，不能按“符号”摆放。而这段代码必须独占一个 4KB 页且页对齐，因此，给它一个独立的段名，
        # 在链接脚本里先 ALIGN(0x1000) 再放它，并用 ASSERT 卡住大小。.globl 声明全局符号，
        # trampoline 是页起点的标签

.section trampsec
.globl trampoline
.globl usertrap
trampoline:
.align 4
.globl uservec

        # 用户态发生任何陷入（系统调用、中断、异常）时，执行的第一段代码。它要在“手里一个空闲寄存器都没有，
        # 页表还是用户页表、栈还是用户栈”的条件下，把用户的通用寄存器保存下来，再切到内核环境，最后跳进
        # C 函数 usertrap

uservec:    
	#
        # trap.c sets stvec to point here, so
        # traps from user space start here,
        # in supervisor mode, but with a
        # user page table.
        #

        # save user a0 in sscratch so
        # a0 can be used to get at TRAPFRAME.
        # 要往内存里存寄存器，就必须先有一个寄存器存放基地址，但所有寄存器都装着用户数据。解决方法是把用户
        # 的 a0 暂存到 sscratch 里（CSR 不属于通用寄存器，用户访问不到），这样 a0 就空出来了
        csrw sscratch, a0

        # each process has a separate p->trapframe memory area,
        # but it's mapped to the same virtual address
        # (TRAPFRAME) in every process's user page table.
        # 让 a0 指向 trapframe
        li a0, TRAPFRAME
        
        # save the user registers in TRAPFRAME
        # 保存除 a0 外的 30 个用户寄存器（a0 稍后经 sscratch 保存）
        sd ra, 40(a0)
        sd sp, 48(a0)
        sd gp, 56(a0)
        sd tp, 64(a0)
        sd t0, 72(a0)
        sd t1, 80(a0)
        sd t2, 88(a0)
        sd s0, 96(a0)
        sd s1, 104(a0)
        sd a1, 120(a0)
        sd a2, 128(a0)
        sd a3, 136(a0)
        sd a4, 144(a0)
        sd a5, 152(a0)
        sd a6, 160(a0)
        sd a7, 168(a0)
        sd s2, 176(a0)
        sd s3, 184(a0)
        sd s4, 192(a0)
        sd s5, 200(a0)
        sd s6, 208(a0)
        sd s7, 216(a0)
        sd s8, 224(a0)
        sd s9, 232(a0)
        sd s10, 240(a0)
        sd s11, 248(a0)
        sd t3, 256(a0)
        sd t4, 264(a0)
        sd t5, 272(a0)
        sd t6, 280(a0)

	# save the user a0 in p->trapframe->a0
        # 从 sscratch 里取回用户的 a0
        csrr t0, sscratch
        sd t0, 112(a0)

        # initialize kernel stack pointer, from p->trapframe->kernel_sp
        # 从 trapframe 头部取回内核环境
        # trapframe 前 5 个字段不是用户寄存器：其中 kernel_satp/kernel_sp/kernel_trap/kernel_hartid 是
        # prepare_return 上次回用户态前留下的“回内核的路条”，epc（偏移 24）则是用户 PC
        # sp：换成该进程的内核栈栈顶。进程在用户态时，它的内核栈一定是空的，所以每次从栈顶开始用
        ld sp, 8(a0)

        # make tp hold the current hartid, from p->trapframe->kernel_hartid
        # 用户可以随便改 tp，必须恢复成 hartid，否则 cpuid()/mycpu() 会算错。用户态期间进程不会换 CPU
        # （换 CPU 必须陷入内核再调度），所以上次 prepare_return 记下的 hartid 就是当前 CPU
        ld tp, 32(a0)

        # load the address of usertrap(), from p->trapframe->kernel_trap
        # usertrap 的函数地址
        ld t0, 16(a0)

        # fetch the kernel page table address, from p->trapframe->kernel_satp.
        # 内核页表的 satp 值
        ld t1, 0(a0)

        # wait for any previous memory operations to complete, so that
        # they use the user page table.
        # 切换到内核页表并调用 usertrap
        sfence.vma zero, zero

        # install the kernel page table.
        csrw satp, t1

        # flush now-stale user entries from the TLB.
        sfence.vma zero, zero

        # call usertrap()
        jalr t0

.globl userret
userret:
        # userret 和 uservec 完全对称：uservec 是“从用户态进内核，保存现场”，userret 是“从内核回
        # 用户态，恢复现场”
        # usertrap() returns here, with user satp in a0.
        # return from kernel to user.

        # flush icache, in case this is the first time
        # we're running this proc on this hart.
        # 刷新指令缓存，保证之后取指能看到之前的写入
        fence.i

        # switch to the user page table.
        # 切换页表，第一个 sfence 让之前的访存完成（走的是内核页表）
        sfence.vma zero, zero
        csrw satp, a0          # satp <-- 用户页表
        sfence.vma zero, zero  # 清掉 TLB 里的内核页表项

        li a0, TRAPFRAME       # a0 指向 trapframe

        # restore all but a0 from TRAPFRAME
        # 恢复除 a0 外的 30 个通用寄存器（a0 最后恢复）
        ld ra, 40(a0)
        ld sp, 48(a0)
        ld gp, 56(a0)
        ld tp, 64(a0)
        ld t0, 72(a0)
        ld t1, 80(a0)
        ld t2, 88(a0)
        ld s0, 96(a0)
        ld s1, 104(a0)
        ld a1, 120(a0)
        ld a2, 128(a0)
        ld a3, 136(a0)
        ld a4, 144(a0)
        ld a5, 152(a0)
        ld a6, 160(a0)
        ld a7, 168(a0)
        ld s2, 176(a0)
        ld s3, 184(a0)
        ld s4, 192(a0)
        ld s5, 200(a0)
        ld s6, 208(a0)
        ld s7, 216(a0)
        ld s8, 224(a0)
        ld s9, 232(a0)
        ld s10, 240(a0)
        ld s11, 248(a0)
        ld t3, 256(a0)
        ld t4, 264(a0)
        ld t5, 272(a0)
        ld t6, 280(a0)

	# restore user a0
        ld a0, 112(a0)
        
        # return to user mode and user pc.
        # prepare_return() sets up sstatus and sepc.
        sret
