; vim: set ft=asm6502-2 ts=8 et:
;----------------------------------------------------------------------
; systemd : first program started by Orix, stored in a ROM bank
;
; The kernel starts the first command of this bank at boot time, before
; the shell (header "AS", see kernel/docs/autostart.md) : sysinit. It loads
; the banks of /etc/banks.cnf (see banks.s), then runs autoboot.
;
; autoboot reads the shebang of /etc/autoboot and runs the file with:
;       #!/bin/bash, #!/bin/sh  bash /etc/autoboot   (bash ROM)
;       #!/bin/submit           submit /etc/autoboot (/bin/submit)
;
; There is no /bin/bash on the sdcard, so only the last part of the path
; is used : it selects the command given to XEXEC, which searches the ROM
; banks first, then /bin.
;----------------------------------------------------------------------
.feature loose_char_term, string_escapes, dollar_in_identifiers
.feature labels_without_colons

.setcpu "6502"

;----------------------------------------------------------------------
;                       cc65 includes
;----------------------------------------------------------------------
.include "telestrat.inc"
.include "errno.inc"
.include "fcntl.inc"

;----------------------------------------------------------------------
;                       Orix SDK includes
;----------------------------------------------------------------------
.include "SDK.mac"

;----------------------------------------------------------------------
;                       Application includes
;----------------------------------------------------------------------
.include "macros/rom_cmd.mac"

; banks.s
.import sysinit, bkload
.export autoboot, run_command, copy_tramp

;----------------------------------------------------------------------
;                       Defines / Constants
;----------------------------------------------------------------------
AUTOSTART_MAGIC = 'A' + 'S' * 256       ; $FFF1-$FFF2: start at boot

HEADER_SIZE     = 64                    ; Bytes of the file kept (with 0)
HEADER_MAX      = HEADER_SIZE - 1
COMMAND_SIZE    = 32                    ; "submit /etc/autoboot" + 0

; Buffer (one malloc), offsets from (buffer)
COMMAND_OFF     = HEADER_SIZE           ; File path, then command line
TRAMP_OFF       = COMMAND_OFF + COMMAND_SIZE
BUFFER_SIZE     = TRAMP_OFF + (exec_tramp_end - exec_tramp)

KEY_TAB         = $09
KEY_LF          = $0A
KEY_CR          = $0D

TWIL_REGISTER := $0342                  ; Twilighte: ROM/RAM banks select
TWIL_BANK     := $0343                  ; Twilighte: set of banks

; Kernel globals written by XEXEC (see kernel/memmap.md). They hold the
; bank/set to return to when the current XEXEC ends : the XEXEC done here
; overwrites the values of the one which started autoboot.
KERNEL_KERNEL_XEXEC_BNKOLD        := $0205
KERNEL_SAVE_XEXEC_CURRENT_SET     := $0207
KERNEL_SAVE_XEXEC_CURRENT_ROM_RAM := $0208

;----------------------------------------------------------------------
;                               Zero Page
;----------------------------------------------------------------------
; The kernel saves 16 bytes from userzp ($8C, VARLNG) for each process
buffer        := VARLNG+0               ; 2 bytes: main buffer (malloc)
cmdline       := VARLNG+2               ; 2 bytes: buffer + COMMAND_OFF
tramp         := VARLNG+4               ; 2 bytes: buffer + TRAMP_OFF
fp            := VARLNG+6               ; 2 bytes: /etc/autoboot
string        := VARLNG+8               ; 2 bytes: string in this ROM
name_start    := VARLNG+10              ; 1 byte : interpreter in header
name_end      := VARLNG+11              ; 1 byte : first char after it

;----------------------------------------------------------------------
;                               Strings
;----------------------------------------------------------------------
.pushseg
        .segment "RODATA"
        str_path:
                .asciiz "/etc/autoboot"
        str_starting:
                .asciiz "Starting "
        str_oom:
                .asciiz "autoboot: out of memory\r\n"
        str_no_shebang:
                .asciiz "/etc/autoboot: no shebang\r\n"
        str_unknown:
                .asciiz "/etc/autoboot: unknown interpreter\r\n"
        str_not_found:
                .asciiz ": not found\r\n"

        str_bash:
                .asciiz "bash"
        str_sh:
                .asciiz "sh"
        str_submit:
                .asciiz "submit"

        str_run_bash:
                .asciiz "bash /etc/autoboot"
        str_run_submit:
                .asciiz "submit /etc/autoboot"
        str_run_end:
        .assert str_run_end - str_run_submit <= COMMAND_SIZE, error, "command line too long"

        ; Interpreter (last part of the shebang path), command line
        interpreters:
                .addr   str_bash, str_run_bash
                .addr   str_sh, str_run_bash
                .addr   str_submit, str_run_submit
        interpreters_end:

        ;--------------------------------------------------------------
        ; XEXEC trampoline, copied in RAM at (buffer)+TRAMP_OFF.
        ;
        ; When the command is not found, XEXEC returns without restoring
        ; the Twilighte registers, so the BRK would not come back in this
        ; bank. The two 'lda #' operands are patched with our own values.
        ; (same routine as the bash ROM)
        ;
        ; Input : AY command line (in RAM). Output: XEXEC registers.
        ;--------------------------------------------------------------
        exec_tramp:
                ldx     #$00            ; Fork: run as a child process
                .byte   $00, XEXEC
                pha
        exec_tramp_register = * + 1
                lda     #$00
                sta     TWIL_REGISTER
        exec_tramp_bank = * + 1
                lda     #$00
                sta     TWIL_BANK
                pla
                rts
        exec_tramp_end:
.popseg

;----------------------------------------------------------------------
; ROM definition
;----------------------------------------------------------------------
        ; sysinit must stay the first command: it's the one which is
        ; started by the kernel
        add_command "sysinit"
        add_command "autoboot"
        add_command "bkload"

        set_orix_vectors $01, AUTOSTART_MAGIC, "systemd 2026.4"

        set_cpu_vectors rom_start, rom_start, IRQVECTOR

;----------------------------------------------------------------------
;                            ROM code
;----------------------------------------------------------------------
.proc rom_start
                rts
.endproc

;----------------------------------------------------------------------
; autoboot command
;
; It must always return, or else the kernel never starts the shell.
;
; Output:
;       A : 0 OK or no /etc/autoboot, 1 error
;----------------------------------------------------------------------
.proc autoboot
                malloc  #BUFFER_SIZE, buffer
                lda     buffer
                ora     buffer+1
                bne     @mem_ok
                print   str_oom
                lda     #$01
                rts

        @mem_ok:
                jsr     init_buffer

                jsr     read_header
                bcc     @header_ok
                lda     #$00                    ; No file: nothing to do
                beq     @free

        @header_ok:
                jsr     parse_shebang
                bcc     @shebang_ok
                print   str_no_shebang
                jmp     @error

        @shebang_ok:
                jsr     find_interpreter
                bcc     @run
                print   str_unknown
                jmp     @error

        @run:
                jsr     run_command
                bcc     @success

        @error:
                lda     #$01
                bne     @free
        @success:
                lda     #$00
        @free:
                pha
                mfree   (buffer)
                pla
                rts
.endproc

;----------------------------------------------------------------------
; Compute the pointers in the buffer, clear the header and copy the XEXEC
; trampoline in RAM
;----------------------------------------------------------------------
.proc init_buffer
                clc
                lda     buffer
                adc     #COMMAND_OFF
                sta     cmdline
                lda     buffer+1
                adc     #$00
                sta     cmdline+1

                clc
                lda     buffer
                adc     #TRAMP_OFF
                sta     tramp
                lda     buffer+1
                adc     #$00
                sta     tramp+1

                ; The header is always 0 terminated, even for a short file
                ldy     #HEADER_SIZE - 1
                lda     #$00
        @clear:
                sta     (buffer),y
                dey
                bpl     @clear
                ; Fall through
.endproc

;----------------------------------------------------------------------
; Copy the XEXEC trampoline in (tramp), for run_command
;----------------------------------------------------------------------
.proc copy_tramp
                ldy     #exec_tramp_end - exec_tramp - 1
        @copy:
                lda     exec_tramp,y
                sta     (tramp),y
                dey
                bpl     @copy

                ldy     #exec_tramp_register - exec_tramp
                lda     TWIL_REGISTER
                sta     (tramp),y
                ldy     #exec_tramp_bank - exec_tramp
                lda     TWIL_BANK
                sta     (tramp),y
                rts
.endproc

;----------------------------------------------------------------------
; Copy a string of this ROM in (cmdline): the kernel can't read paths and
; command lines in a bank
;
; Input:
;       (string) : 0 terminated, COMMAND_SIZE chars max
;----------------------------------------------------------------------
.proc copy_to_command
                ldy     #$FF
        @loop:
                iny
                lda     (string),y
                sta     (cmdline),y
                bne     @loop
                rts
.endproc

;----------------------------------------------------------------------
; Read the first bytes of /etc/autoboot in (buffer)
;
; Output:
;       C=0 : OK
;       C=1 : can't open the file
;----------------------------------------------------------------------
.proc read_header
                lda     #<str_path
                sta     string
                lda     #>str_path
                sta     string+1
                jsr     copy_to_command

                fopen   (cmdline), O_RDONLY,,fp
                cpx     #$FF
                bne     @opened
                cmp     #$FF
                bne     @opened
                sec
                rts

        @opened:
                fread   (buffer), #HEADER_MAX, 1, fp
                ; Closed before the interpreter starts: it opens it again
                fclose  (fp)
                clc
                rts
.endproc

;----------------------------------------------------------------------
; Find the name of the interpreter in the header : last part of the path,
; "#! /bin/bash -x" gives "bash"
;
; Output:
;       C=0 : OK, name_start and name_end are offsets in (buffer)
;       C=1 : no shebang
;----------------------------------------------------------------------
.proc parse_shebang
                ldy     #$00
                lda     (buffer),y
                cmp     #'#'
                bne     @no_shebang
                iny
                lda     (buffer),y
                cmp     #'!'
                bne     @no_shebang

        @skip_spaces:
                iny
                lda     (buffer),y
                cmp     #' '
                beq     @skip_spaces
                cmp     #KEY_TAB
                beq     @skip_spaces

                sty     name_start
                dey
        @next_char:
                iny
                lda     (buffer),y
                beq     @end
                cmp     #' '
                beq     @end
                cmp     #KEY_TAB
                beq     @end
                cmp     #KEY_CR
                beq     @end
                cmp     #KEY_LF
                beq     @end
                cmp     #'/'
                bne     @next_char
                sty     name_start              ; The name is after the
                inc     name_start              ; last '/'
                bne     @next_char

        @end:
                sty     name_end
                cpy     name_start              ; Empty name ?
                beq     @no_shebang
                clc
                rts

        @no_shebang:
                sec
                rts
.endproc

;----------------------------------------------------------------------
; Search the interpreter in the table and copy its command line in
; (cmdline)
;
; Output:
;       C=0 : OK
;       C=1 : unknown interpreter
;----------------------------------------------------------------------
.proc find_interpreter
                ldx     #$00                    ; X = offset in the table
        @next:
                ; string = name - name_start: the same Y is used for both
                sec
                lda     interpreters,x
                sbc     name_start
                sta     string
                lda     interpreters+1,x
                sbc     #$00
                sta     string+1

                ldy     name_start
        @compare:
                cpy     name_end
                beq     @end_of_name
                lda     (buffer),y
                cmp     (string),y
                bne     @different
                iny
                bne     @compare

        @end_of_name:
                lda     (string),y              ; Same length ?
                beq     @found

        @different:
                inx
                inx
                inx
                inx
                cpx     #interpreters_end - interpreters
                bne     @next
                sec
                rts

        @found:
                lda     interpreters+2,x
                sta     string
                lda     interpreters+3,x
                sta     string+1
                jsr     copy_to_command
                clc
                rts
.endproc

;----------------------------------------------------------------------
; Run (cmdline) and wait for its end
;
; Output:
;       C=0 : OK
;       C=1 : command not found, message displayed
;----------------------------------------------------------------------
.proc run_command
                print   str_starting
                print   (cmdline)
                crlf

                lda     KERNEL_KERNEL_XEXEC_BNKOLD
                pha
                lda     KERNEL_SAVE_XEXEC_CURRENT_SET
                pha
                lda     KERNEL_SAVE_XEXEC_CURRENT_ROM_RAM
                pha

                lda     cmdline
                ldy     cmdline+1
                jsr     call_tramp              ; Y = EOK or error

                pla
                sta     KERNEL_SAVE_XEXEC_CURRENT_ROM_RAM
                pla
                sta     KERNEL_SAVE_XEXEC_CURRENT_SET
                pla
                sta     KERNEL_KERNEL_XEXEC_BNKOLD

                cpy     #EOK
                beq     @ok
                print   (cmdline)
                print   str_not_found
                sec
                rts
        @ok:
                clc
                rts

        call_tramp:
                jmp     (tramp)
.endproc
