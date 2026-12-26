; vim: set ft=asm6502-2 ts=8 et:
;----------------------------------------------------------------------
; Load ROM files in the RAM banks at boot time
;
; sysinit  : started by the kernel. Loads the banks of /etc/banks.cnf,
;            starts them, then runs autoboot
; bkload   : the same without autoboot, to type in the shell.
;            -f : load again the banks which are already in RAM, even with the
;            same signature (ROM built again without a new version)
;            -l NAME : does not read /etc/banks.cnf, loads the newest
;            /usr/share/NAME/<version>/NAME.rom
;
; /etc/banks.cnf : path of one .rom (16 KB) by line, '#' for a comment.
; A bank is already there if its first command is found in another bank
; (the kernel searches the commands by name, ROM banks first) :
; - in a ROM bank : the file is ignored
; - in a RAM bank with the same signature : nothing to do. After a reset,
;   the kernel has already started it
; - in a RAM bank with another signature : loaded again in this bank
; Otherwise it is loaded in a free RAM bank.
;
; All the files are loaded before the first bank is started : usbcore
; uses the CH376, like the sdcard. Like the kernel does, only the banks
; with "AS" in $FFF1-$FFF2 are started, with their first command.
;----------------------------------------------------------------------
.setcpu "6502"
.macpack longbranch

.include "telestrat.inc"
.include "fcntl.inc"
.include "stdio.inc"

.export sysinit, bkload

.import autoboot, run_command, copy_tramp

;----------------------------------------------------------------------
;                       Defines / Constants
;----------------------------------------------------------------------
TWIL_REGISTER   := $0342                ; b5 : RAM banks
TWIL_BANK       := $0343                ; Set of banks
RAM_BIT         = %00100000

KERNEL_KERNEL_XEXEC_BNKOLD        := $0205
KERNEL_SAVE_XEXEC_CURRENT_SET     := $0207
KERNEL_SAVE_XEXEC_CURRENT_ROM_RAM := $0208

XBANK                = $01
KERNEL_ALLOCATE_BANK = $01
KERNEL_FREE_BANK     = $02
BANK_TYPE            = $01              ; Application

; Index for XVARS
KERNEL_PROCESS_TABLE = 0                ; Starts with one byte by process, 0 : free
KERNEL_MAX_PROCESS   = 8                ; The value is in A

; Ids of the banks, like in the kernel : 1-32 ROM, 33-64 RAM, by sets of 4
; $80 + n : fixed bank n (5 to 7), in all the sets
FIXED_BANK      = $80
LAST_ROM_ID     = 32
LAST_RAM_ID     = 64
SET4_ID         = 4*4+1                 ; ROM banks 1-3 of the set 4 = banks 5-7

; Header of a bank, from $FFF0
HEADER          := $FFF0
HEADER_SIZE     = 16
HEADER_MAGIC    = 1                     ; "AS" : autostart
HEADER_NAMES    = 5
HEADER_COUNT    = 7
HEADER_SIGN     = 8
HEADER_IRQ      = 14
BANK_START      = $C000
BANK_PAGES      = 64

; V_FLAGS
FLAG_VERBOSE    = 1                     ; Display the banks which are already there
FLAGS_LATEST    = 2                     ; Verbose, load the newest ROM of a folder
FLAGS_FORCE     = 3                     ; Verbose, and load again the RAM banks

; CH376 : list of a folder
CH376_GET_STATUS        = $22
CH376_RD_USB_DATA0      = $27
CH376_SET_FILE_NAME     = $2F
CH376_FILE_OPEN         = $32
CH376_FILE_ENUM_GO      = $33
CH376_USB_INT_DISK_READ = $1D

ENTRY_SIZE      = 32                    ; Folder entry : 8 + 3 chars, attributes
ENTRY_ATTR      = 11
ATTR_FOLDER     = %00010000

KEY_LF          = $0A
KEY_CR          = $0D

;----------------------------------------------------------------------
;                               Zero Page
;----------------------------------------------------------------------
; The kernel saves 16 bytes from userzp ($8C, VARLNG) for each process.
; cmdline and tramp are the ones of systemd.s, for run_command
mem             := VARLNG+0             ; 2 bytes: block (malloc)
cmdline         := VARLNG+2             ; 2 bytes: mem + V_NAME
tramp           := VARLNG+4             ; 2 bytes: mem + V_TRAMP
fp              := VARLNG+6             ; 2 bytes
data            := VARLNG+8             ; 2 bytes: mem + DATA_OFF
ptr             := VARLNG+10            ; 2 bytes: pointer in a bank
bank_register   := VARLNG+12            ; Selected bank : $342
bank_set        := VARLNG+13            ;                 $343
bank_number     := VARLNG+14            ;                 1 to 7
tmp             := VARLNG+15

; Arguments of bkload -l, before the other uses of these variables
args            := fp
arg_name        := bank_register        ; 2 bytes

;----------------------------------------------------------------------
;                               Block
;----------------------------------------------------------------------
; First page : routine and variables, offsets from (mem)
V_CODE          = 0                     ; Must be 0 : jmp (mem)
V_TRAMP         = 72
V_PATH          = 104
PATH_SIZE       = 64
V_NAME          = V_PATH + PATH_SIZE    ; First command of the file
NAME_SIZE       = 16                    ; Same max as the kernel
V_SIGN          = V_NAME + NAME_SIZE    ; Signature of the file, truncated
SIGN_SIZE       = 40
V_FILE_NAMES    = V_SIGN + SIGN_SIZE    ; 2 bytes: addresses in the file
V_FILE_SIGN     = V_FILE_NAMES + 2      ; 2 bytes
V_BANK_NAMES    = V_FILE_SIGN + 2       ; 2 bytes: addresses in the bank
V_BANK_SIGN     = V_BANK_NAMES + 2      ; 2 bytes
V_CONF_POS      = V_BANK_SIGN + 2       ; 2 bytes: next char of the conf
V_ID            = V_CONF_POS + 2        ; Bank being read
V_FOUND         = V_ID + 1              ; Bank to load
V_PENDING       = V_FOUND + 1           ; Number of banks to start
V_INDEX         = V_PENDING + 1
V_FLAGS         = V_INDEX + 1
V_RESULT        = V_FLAGS + 1
.assert V_RESULT < 256, error, "variables too long"

DATA_OFF        = 256                   ; One page of the file
CONF_OFF        = 512
CONF_SIZE       = 1024                  ; + \0
BLOCK_SIZE      = CONF_OFF + CONF_SIZE + 1

;----------------------------------------------------------------------
;                               Macros
;----------------------------------------------------------------------
.macro call function
                .byte   $00, function
.endmacro

.macro say string
                lda     #<(string)
                ldy     #>(string)
                call    XWSTR0
.endmacro

.macro getvar offset
                ldy     #offset
                lda     (mem),y
.endmacro

.macro setvar offset
                ldy     #offset
                sta     (mem),y
.endmacro

; Return from a routine of load_file with an error
.macro error string
                lda     #<(string)
                ldy     #>(string)
                sec
                rts
.endmacro

;----------------------------------------------------------------------
;                               Strings
;----------------------------------------------------------------------
.segment "RODATA"
str_conf:       .asciiz "/etc/banks.cnf"
str_prefix:     .asciiz "bkload: "
str_separator:  .asciiz ": "
str_crlf:       .byte   $0D, $0A, 0
str_sysinit:    .byte   "Starting sysinit", $0D, $0A, 0
str_loading:    .asciiz "Loading bank "
str_in_rom:     .asciiz "in ROM"
str_present:    .asciiz "already loaded"

str_usage:      .byte   "usage: bkload [-f | -l name]", $0D, $0A, 0
str_share:      .asciiz "/usr/share/"
str_rom:        .asciiz ".rom"
err_no_rom:     .asciiz "no ROM"
err_memory:     .byte   "bkload: out of memory", $0D, $0A, 0
err_open:       .asciiz "cannot open"
err_long:       .asciiz "too long, truncated"
err_rom:        .asciiz "not a 16 KB ROM"
err_version:    .asciiz "other version in ROM"
err_process:    .byte   ": not started, too many processes", $0D, $0A, 0
err_used:       .asciiz "in use by this command"
err_full:       .asciiz "no free RAM bank"
err_read:       .asciiz "read error"
err_write:      .asciiz "bad RAM bank"

; Copied in (mem) : the bank of this code is replaced during the access.
; The interrupts are masked, about 4 ms for a page.
; In : A = 0 : read the byte (ptr),y of the selected bank. Returns it in A, Y is kept
;      A = 1 : copy (data),y to (ptr),y in the selected bank, until the end of the page
bank_access:
                php
                sei
                tax
                lda     TWIL_REGISTER
                pha
                lda     TWIL_BANK
                pha
                lda     VIA2::PRA
                pha
                lda     bank_register
                sta     TWIL_REGISTER
                lda     bank_set
                sta     TWIL_BANK
                lda     VIA2::PRA
                and     #%11111000
                ora     bank_number
                sta     VIA2::PRA
                cpx     #$00
                bne     @write
                lda     (ptr),y
                tax
                clv
                bvc     @end                    ; Always
        @write:
                lda     (data),y
                sta     (ptr),y
                iny
                bne     @write
        @end:
                pla
                sta     VIA2::PRA
                pla
                sta     TWIL_BANK
                pla
                sta     TWIL_REGISTER
                plp
                txa
                rts
bank_access_end:
.assert bank_access_end - bank_access <= V_TRAMP, error, "bank_access too long"

.segment "CODE"

;----------------------------------------------------------------------
; Commands
;----------------------------------------------------------------------
.proc sysinit
                say     str_sysinit
                lda     #$00
                jsr     load_banks
                jmp     autoboot
.endproc

.proc bkload
                ; The zero page is not used yet by load_banks
                lda     #$00
                call    XMAINARGS
                sta     mem
                sty     mem+1
                stx     tmp                     ; argc, 0 : out of memory

                lda     #FLAG_VERBOSE
                sta     data
                ldx     #$01
        @next:
                cpx     tmp
                bcs     @end
                stx     data+1
                lda     mem
                ldy     mem+1
                call    XGETARGV
                sta     ptr
                sty     ptr+1
                ldy     #$00
                lda     (ptr),y
                beq     @next_arg               ; Space at the end of the line
                cmp     #'-'
                bne     @usage
                iny
                lda     (ptr),y
                cmp     #'l'
                beq     @latest
                cmp     #'f'
                bne     @usage
                iny
                lda     (ptr),y
                bne     @usage
                lda     #FLAGS_FORCE
                sta     data
        @next_arg:
                ldx     data+1
                inx
                bne     @next                   ; Always

        @latest:
                iny
                lda     (ptr),y
                bne     @usage
                inc     data+1
                ldx     data+1
                cpx     tmp
                bcs     @usage
                lda     mem
                ldy     mem+1
                call    XGETARGV
                sta     arg_name
                sty     arg_name+1
                ldy     #$00                    ; 1 to 8 chars
        @check_name:
                lda     (arg_name),y
                beq     @end_of_name
                cmp     #'/'
                beq     @usage
                iny
                cpy     #8+1
                bne     @check_name
                beq     @usage                  ; Always
        @end_of_name:
                tya
                beq     @usage
                lda     #FLAGS_LATEST
                sta     data
                bne     @next_arg               ; Always

        @usage:
                jsr     @free
                say     str_usage
                lda     #$01
                rts
        @end:
                lda     data
                cmp     #FLAGS_LATEST
                bne     @free_args
                lda     mem                     ; Freed by run
                sta     args
                lda     mem+1
                sta     args+1
                lda     data
                jmp     load_banks
        @free_args:
                jsr     @free
                lda     data
                jmp     load_banks

        @free:
                lda     mem
                ldy     mem+1
                beq     @no_memory
                call    XFREE
        @no_memory:
                rts
.endproc

;----------------------------------------------------------------------
; Input  : A = V_FLAGS
; Output : A = 0 OK, 1 at least one error
;----------------------------------------------------------------------
.proc load_banks
                tax
                ; XBANK and XEXEC overwrite the bank to return to at the end
                ; of this command
                lda     KERNEL_KERNEL_XEXEC_BNKOLD
                pha
                lda     KERNEL_SAVE_XEXEC_CURRENT_SET
                pha
                lda     KERNEL_SAVE_XEXEC_CURRENT_ROM_RAM
                pha
                txa
                jsr     run
                tax
                pla
                sta     KERNEL_SAVE_XEXEC_CURRENT_ROM_RAM
                pla
                sta     KERNEL_SAVE_XEXEC_CURRENT_SET
                pla
                sta     KERNEL_KERNEL_XEXEC_BNKOLD
                txa
                rts
.endproc

.proc run
                sta     tmp
                lda     #<BLOCK_SIZE
                ldy     #>BLOCK_SIZE
                call    XMALLOC
                sta     mem
                sty     mem+1
                ora     mem+1
                bne     @allocated
                say     err_memory
                lda     #$01
                rts

        @allocated:
                jsr     init
                getvar  V_FLAGS
                cmp     #FLAGS_LATEST
                bne     @conf
                jsr     copy_name
                jsr     reserve_banks
                jsr     find_latest
                bcs     @no_rom
                jsr     load_file
                jmp     @start
        @no_rom:
                lda     #<err_no_rom
                ldy     #>err_no_rom
                jsr     print_error
                jmp     @free
        @conf:
                jsr     read_conf
                bcs     @free                   ; No configuration
                jsr     reserve_banks
        @next_file:
                jsr     next_line
                bcs     @start
                jsr     load_file
                jmp     @next_file
        @start:
                jsr     start_banks
        @free:
                getvar  V_RESULT
                pha
                lda     mem
                ldy     mem+1
                call    XFREE
                pla
                rts
.endproc

.proc init
                ldy     mem+1
                iny
                sty     data+1
                lda     mem
                sta     data

                clc
                adc     #V_NAME
                sta     cmdline
                lda     mem+1
                adc     #$00
                sta     cmdline+1
                clc
                lda     mem
                adc     #V_TRAMP
                sta     tramp
                lda     mem+1
                adc     #$00
                sta     tramp+1

                lda     #$00
                tay
        @clear:
                sta     (mem),y
                iny
                bne     @clear

                ldy     #bank_access_end - bank_access - 1
        @copy:
                lda     bank_access,y
                sta     (mem),y
                dey
                bpl     @copy

                lda     tmp
                setvar  V_FLAGS
                jmp     copy_tramp
.endproc

;----------------------------------------------------------------------
; Display
;----------------------------------------------------------------------
; The string (mem)+A
.proc print_var
                clc
                adc     mem
                pha
                lda     mem+1
                adc     #$00
                tay
                pla
                call    XWSTR0
                rts
.endproc

; "path: message". AY = message
.proc print_path
                pha
                tya
                pha
                lda     #V_PATH
                jsr     print_var
                say     str_separator
                pla
                tay
                pla
                call    XWSTR0
                say     str_crlf
                rts
.endproc

.proc print_error
                pha
                tya
                pha
                say     str_prefix
                lda     #$01
                setvar  V_RESULT
                pla
                tay
                pla
                jmp     print_path
.endproc

; "path: message", only for bkload
.proc print_verbose
                tax
                tya
                pha
                getvar  V_FLAGS
                cmp     #FLAG_VERBOSE           ; C=1 : verbose
                pla
                tay
                txa
                bcs     print_path
                rts
.endproc

; "Loading bank 34: signature", before the copy (almost 1 s)
.proc print_loading
                say     str_loading
                getvar  V_FOUND
                ldx     #'0'
        @tens:
                cmp     #10
                bcc     @units
                sbc     #10
                inx
                bne     @tens                   ; Always
        @units:
                pha
                txa
                call    XWR0
                pla
                ora     #'0'
                call    XWR0
                say     str_separator
                lda     #V_SIGN
                jsr     print_var
                say     str_crlf
                rts
.endproc

;----------------------------------------------------------------------
; Files
;----------------------------------------------------------------------
; Open the file V_PATH. C=1 : error
.proc open_path
                clc
                lda     mem
                adc     #V_PATH
                pha
                lda     mem+1
                adc     #$00
                tax
                pla
                ldy     #O_RDONLY
                call    XOPEN
                sta     fp
                stx     fp+1
                cpx     #$FF                    ; C=1 : $FFFF
                rts
.endproc

.proc close_file
                lda     fp
                ldy     fp+1
                call    XCLOSE
                rts
.endproc

; Read A bytes (0 : 256) in (data). Returns the length in A and X
.proc read_data
                pha
                lda     data
                sta     PTR_READ_DEST
                lda     data+1
                sta     PTR_READ_DEST+1
                pla
                ldy     #$00
                tax
                bne     @read
                iny
        @read:
                ldx     fp
                call    XFREAD
                rts
.endproc

; Go to the address AY of the bank, in the file
.proc seek_address
                pha
                lda     #$00
                sta     RESB
                sta     RESB+1
                sta     RES+1
                lda     fp
                sta     RES
                tya
                and     #%00111111              ; - $C000
                tay
                pla
                ldx     #SEEK_SET
                call    XFSEEK
                rts
.endproc

;----------------------------------------------------------------------
; Read /etc/banks.cnf. C=1 : no file
;----------------------------------------------------------------------
.proc read_conf
                ldx     #$00
                ldy     #V_PATH
        @path:
                lda     str_conf,x
                sta     (mem),y
                iny
                inx
                cmp     #$00
                bne     @path

                jsr     open_path
                bcc     @opened
                getvar  V_FLAGS
                beq     @no_conf
                lda     #<err_open
                ldy     #>err_open
                jsr     print_error
        @no_conf:
                sec
                rts

        @opened:
                clc
                lda     mem
                sta     PTR_READ_DEST
                setvar  V_CONF_POS
                lda     mem+1
                adc     #>CONF_OFF
                sta     PTR_READ_DEST+1
                setvar  V_CONF_POS+1
                ldx     fp
                lda     #<CONF_SIZE
                ldy     #>CONF_SIZE
                call    XFREAD

                ; ptr = end of the file : add a \0
                clc
                adc     mem
                sta     ptr
                txa
                adc     mem+1
                adc     #>CONF_OFF
                sta     ptr+1
                ldy     #$00
                tya
                sta     (ptr),y

                lda     #$01                    ; Something more ?
                jsr     read_data
                pha
                jsr     close_file
                pla
                beq     @end
                lda     #<err_long
                ldy     #>err_long
                jsr     print_error
        @end:
                clc
                rts
.endproc

;----------------------------------------------------------------------
; bkload -l NAME : newest ROM of /usr/share/NAME
;
; The names of the folders are versions : 2026.4, 2026.12... A key is made
; from each one, to compare them as numbers : length and chars of the name,
; length and chars of the extension (8.3 names of the CH376).
; If the newest folder has no ROM, the previous one is tried.
;----------------------------------------------------------------------
; Offsets in (data), after the entry of the folder
KEY_SIZE        = 1+8+1+3
KEY_BEST        = ENTRY_SIZE
KEY_LIMIT       = KEY_BEST+16           ; Only the older ones are searched
KEY_ENTRY       = KEY_LIMIT+16

; Copy the argument in V_SIGN (not used before load_file), free the arguments
.proc copy_name
                ldy     #$00
        @copy:
                lda     (arg_name),y
                pha
                tya
                clc
                adc     #V_SIGN
                tay
                pla
                sta     (mem),y
                beq     @end
                tya
                sec
                sbc     #V_SIGN-1
                tay
                bne     @copy                   ; Always
        @end:
                lda     args
                ldy     args+1
                call    XFREE
                rts
.endproc

; C=0 : V_PATH = path of the ROM. C=1 : no ROM, V_PATH = folder
.proc find_latest
                ldy     #KEY_LIMIT              ; Greater than all the keys
                lda     #$FF
                sta     (data),y
        @search:
                jsr     scan_folder
                ldy     #KEY_BEST
                lda     (data),y
                beq     @none
                jsr     rom_path
                jsr     open_path
                bcs     @older
                jsr     close_file
                clc
                rts
        @older:
                lda     #KEY_LIMIT-KEY_BEST
                jsr     ptr_data
                ldy     #KEY_BEST
        @copy:
                lda     (data),y
                sta     (ptr),y
                iny
                cpy     #KEY_BEST+KEY_SIZE
                bne     @copy
                beq     @search                 ; Always
        @none:
                sec
                rts
.endproc

; KEY_BEST = newest folder older than KEY_LIMIT, 0 if none
.proc scan_folder
                ldy     #KEY_BEST
                lda     #$00
                sta     (data),y
                jsr     folder_path
                jsr     open_path
                bcs     @end
                lda     #CH376_SET_FILE_NAME
                sta     CH376_COMMAND
                lda     #'*'
                sta     CH376_DATA
                lda     #$00
                sta     CH376_DATA
                lda     #CH376_FILE_OPEN
        @next:
                sta     CH376_COMMAND
                jsr     ch376_wait
                cmp     #CH376_USB_INT_DISK_READ
                bne     @close
                lda     #CH376_RD_USB_DATA0
                sta     CH376_COMMAND
                lda     CH376_DATA
                cmp     #ENTRY_SIZE
                bne     @close
                ldy     #$00
        @read:
                lda     CH376_DATA
                sta     (data),y
                iny
                cpy     #ENTRY_SIZE
                bne     @read
                jsr     check_entry
                lda     #CH376_FILE_ENUM_GO
                bne     @next                   ; Always
        @close:
                jsr     close_file
        @end:
                rts
.endproc

; Wait for the end of a command of the CH376, 1 s max. A = status
.proc ch376_wait
                ldx     #$00
                ldy     #$00
        @loop:
                lda     CH376_COMMAND           ; b7 = 0 : finished
                bpl     @end
                dex
                bne     @loop
                dey
                bne     @loop
        @end:
                lda     #CH376_GET_STATUS
                sta     CH376_COMMAND
                lda     CH376_DATA
                rts
.endproc

; Keep the entry if it is the newest version
.proc check_entry
        fp_end  := bank_number                  ; Not used here

                ldy     #ENTRY_ATTR
                lda     (data),y
                and     #ATTR_FOLDER
                beq     @end
                ldy     #$00
                lda     (data),y
                cmp     #'0'
                bcc     @end
                cmp     #'9'+1
                bcs     @end

                ldy     #KEY_ENTRY+KEY_SIZE-1
                lda     #$00
        @clear:
                sta     (data),y
                dey
                cpy     #KEY_ENTRY-1
                bne     @clear

                ldy     #$00
                lda     #KEY_ENTRY+1
                ldx     #8
                jsr     @part
                ldy     #8
                lda     #KEY_ENTRY+1-8+9
                ldx     #8+3
                jsr     @part

                ldy     #KEY_LIMIT
                jsr     @compare
                bcs     @end                    ; Not older than the limit
                ldy     #KEY_BEST
                jsr     @compare
                bcc     @end
                beq     @end
                ; ptr = data + KEY_ENTRY - KEY_BEST
                ldy     #KEY_BEST
        @copy:
                lda     (ptr),y
                sta     (data),y
                iny
                cpy     #KEY_BEST+KEY_SIZE
                bne     @copy
        @end:
                rts

        ; Length and chars of a part of the name. Y = first char, X = end,
        ; A = offset of the chars in the page, less Y
        @part:
                sty     tmp                     ; First char
                stx     fp_end
                jsr     ptr_data                ; (ptr),y : char of the key
                ldy     tmp
        @char:
                lda     (data),y
                cmp     #' '
                beq     @length
                sta     (ptr),y
                iny
                cpy     fp_end
                bne     @char
        @length:
                tya
                sec
                sbc     tmp
                ldy     tmp
                dey
                bpl     @store
                ; Y = -1 : the length is before ptr
                pha
                ldy     #KEY_ENTRY
                pla
                sta     (data),y
                rts
        @store:
                sta     (ptr),y
                rts

        ; Compare the entry with the key Y : C=1 : >=, Z=1 : equal
        @compare:
                sty     tmp
                lda     #KEY_ENTRY
                sec
                sbc     tmp
                jsr     ptr_data
                ldy     tmp
                ldx     #KEY_SIZE
        @compare_char:
                lda     (ptr),y
                cmp     (data),y
                bne     @compared
                iny
                dex
                bne     @compare_char
                sec                             ; Equal : Z=1
        @compared:
                rts
.endproc

; ptr = data + A
.proc ptr_data
                clc
                adc     data
                sta     ptr
                lda     data+1
                adc     #$00
                sta     ptr+1
                rts
.endproc

; V_PATH = "/usr/share/NAME". tmp = offset of the end
.proc folder_path
                lda     #V_PATH
                sta     tmp
                ldx     #$00
        @share:
                lda     str_share,x
                beq     append_name
                jsr     append
                inx
                bne     @share                  ; Always
.endproc

.proc append_name
                ldx     #V_SIGN
        @copy:
                txa
                tay
                lda     (mem),y
                beq     append
                jsr     append
                inx
                bne     @copy                   ; Always
.endproc

; Add A to V_PATH, \0 is not counted. X is kept
.proc append
                ldy     tmp
                sta     (mem),y
                cmp     #$00
                beq     @end
                inc     tmp
        @end:
                rts
.endproc

; V_PATH = "/usr/share/NAME/VERSION/NAME.rom", VERSION = KEY_BEST
.proc rom_path
                jsr     folder_path
                lda     #'/'
                jsr     append
                ldx     #KEY_BEST
                jsr     @part
                ldy     #KEY_BEST+9
                lda     (data),y
                beq     @no_extension
                lda     #'.'
                jsr     append
                ldx     #KEY_BEST+9
                jsr     @part
        @no_extension:
                lda     #'/'
                jsr     append
                jsr     append_name
                ldx     #$00
        @rom:
                lda     str_rom,x
                pha
                jsr     append
                inx
                pla
                bne     @rom
                rts

        ; X = offset of a length, followed by the chars
        @part:
                txa
                tay
                lda     (data),y
                sta     bank_number             ; Not used here
        @char:
                inx
                txa
                tay
                lda     (data),y
                jsr     append
                dec     bank_number
                bne     @char
                rts
.endproc

;----------------------------------------------------------------------
; Copy the next path of the configuration in V_PATH. C=1 : no more path
;----------------------------------------------------------------------
.proc next_line
                getvar  V_CONF_POS
                sta     ptr
                getvar  V_CONF_POS+1
                sta     ptr+1

        @start:
                jsr     @get
                beq     @end
                cmp     #' '+1                  ; Spaces, CR, LF
                bcs     @word
                jsr     @inc
                jmp     @start
        @word:
                cmp     #'#'
                bne     @path
        @comment:
                jsr     @inc
                jsr     @get
                beq     @end
                cmp     #KEY_LF
                bne     @comment
                beq     @start                  ; Always

        @path:
                ldx     #V_PATH
        @char:
                jsr     @get
                cmp     #' '+1
                bcc     @end_of_path            ; \0 too
                cpx     #V_PATH+PATH_SIZE-1     ; Too long : the file will not be found
                bcs     @next
                sta     tmp
                txa
                tay
                lda     tmp
                sta     (mem),y
                inx
        @next:
                jsr     @inc
                jmp     @char

        @end_of_path:
                txa
                tay
                lda     #$00
                sta     (mem),y
                lda     ptr
                setvar  V_CONF_POS
                lda     ptr+1
                setvar  V_CONF_POS+1
                clc
                rts

        @end:
                sec
                rts

        @get:
                ldy     #$00
                lda     (ptr),y
                rts
        @inc:
                inc     ptr
                bne     @same_page
                inc     ptr+1
        @same_page:
                rts
.endproc

;----------------------------------------------------------------------
; Access to the banks
;----------------------------------------------------------------------
; Select the bank A for bank_read and bank_write
.proc select_bank
                cmp     #FIXED_BANK
                bcc     @in_set
                and     #%00000111
                sta     bank_number
                lda     TWIL_REGISTER
                sta     bank_register
                lda     TWIL_BANK
                sta     bank_set
                rts

        @in_set:
                sec
                sbc     #$01
                pha
                and     #%00000011
                clc
                adc     #$01
                sta     bank_number
                pla
                lsr
                lsr
                pha
                and     #%00000111
                sta     bank_set
                lda     TWIL_REGISTER
                and     #<~RAM_BIT
                sta     bank_register
                pla
                cmp     #8
                bcc     @rom
                lda     bank_register
                ora     #RAM_BIT
                sta     bank_register
        @rom:
                rts
.endproc

; Byte (ptr),y of the selected bank. Y is kept
.proc bank_read
                lda     #$00
                jmp     (mem)
.endproc

; Copy (data),y to (ptr),y in the selected bank, until the end of the page
.proc bank_write
                lda     #$01
                jmp     (mem)
.endproc

; ptr = HEADER
.proc ptr_header
                lda     #<HEADER
                sta     ptr
                lda     #>HEADER
                sta     ptr+1
                rts
.endproc

;----------------------------------------------------------------------
; Is there a valid ROM in the selected bank ? Same test as the kernel
; Output : Z=1 : yes, V_BANK_NAMES and V_BANK_SIGN are set
;----------------------------------------------------------------------
.proc check_bank
                jsr     ptr_header
                ldy     #HEADER_IRQ
                jsr     bank_read
                cmp     #<IRQVECTOR
                bne     @end
                ldy     #HEADER_COUNT
                jsr     bank_read
                beq     @wrong

                ldy     #HEADER_NAMES
                ldx     #V_BANK_NAMES
                jsr     @address
                bcc     @wrong
                ldy     #HEADER_SIGN
                ldx     #V_BANK_SIGN
                jsr     @address
                bcc     @wrong
                lda     #$00
        @end:
                rts
        @wrong:
                lda     #$01
                rts

        ; Copy an address of the header in the variable X. C=1 : in the bank
        @address:
                stx     tmp
                jsr     @byte
                iny
        @byte:
                jsr     bank_read
                pha
                tya
                tax
                ldy     tmp
                inc     tmp
                pla
                sta     (mem),y
                pha
                txa
                tay
                pla
                cmp     #>BANK_START
                rts
.endproc

;----------------------------------------------------------------------
; Compare a string of the selected bank with a variable
; Input  : X = variable with the address in the bank, A = string in (mem),
;          tmp = offset of the end of this string (max length)
; Output : Z=1 : equal
;----------------------------------------------------------------------
.proc compare_string
                pha
                txa
                tay
                pla
                pha
                ; ptr = address - A : the same Y for both strings
                sta     ptr
                sec
                lda     (mem),y
                sbc     ptr
                sta     ptr
                iny
                lda     (mem),y
                sbc     #$00
                sta     ptr+1
                pla
                tay
        @loop:
                jsr     bank_read
                cmp     (mem),y
                bne     @end
                cmp     #$00
                beq     @end
                iny
                cpy     tmp
                bne     @loop
        @end:
                rts
.endproc

; Is the first command of the selected bank the one of the file ? Z=1 : yes
.proc same_command
                jsr     check_bank
                bne     @end
                lda     #V_NAME+NAME_SIZE
                sta     tmp
                lda     #V_NAME
                ldx     #V_BANK_NAMES
                jmp     compare_string
        @end:
                rts
.endproc

; Same signature ? Z=1 : yes. After same_command
.proc same_signature
                lda     #V_SIGN+SIGN_SIZE-1
                sta     tmp
                lda     #V_SIGN
                ldx     #V_BANK_SIGN
                jmp     compare_string
.endproc

;----------------------------------------------------------------------
; After a reset the kernel only reserves the RAM banks which are started
; automatically : reserve all the ones with a valid ROM, or else they can be
; given to a program. All the free banks are allocated, then the ones
; without ROM are freed
;----------------------------------------------------------------------
.proc reserve_banks
                lda     #$00
                setvar  V_INDEX
        @allocate:
                jsr     allocate_bank
                beq     @allocated
                pha
                getvar  V_INDEX
                tax
                clc
                adc     #$01
                sta     (mem),y
                txa
                tay
                pla
                sta     (data),y
                jmp     @allocate

        @allocated:
                getvar  V_INDEX
                beq     @end
                sec
                sbc     #$01
                sta     (mem),y
                tay
                lda     (data),y
                pha
                jsr     select_bank
                jsr     check_bank
                beq     @keep
                pla
                jsr     free_bank
                jmp     @allocated
        @keep:
                pla
                jmp     @allocated
        @end:
                rts
.endproc

; Returns the id of a free RAM bank in A, or Z=1
.proc allocate_bank
                lda     #KERNEL_ALLOCATE_BANK
                ldx     #BANK_TYPE
                call    XBANK
                cmp     #$00
                rts
.endproc

; Free the RAM bank A
.proc free_bank
                tax
                lda     #KERNEL_FREE_BANK
                call    XBANK
                rts
.endproc

;----------------------------------------------------------------------
; Load the file V_PATH if needed
;----------------------------------------------------------------------
.proc load_file
                jsr     open_path
                bcs     @open_error
                jsr     @load
                php
                pha
                tya
                pha
                jsr     close_file
                pla
                tay
                pla
                plp
                bcs     @error
                rts
        @open_error:
                lda     #<err_open
                ldy     #>err_open
        @error:
                jmp     print_error

        ; C=1 : error, AY = message
        @load:
                jsr     read_info
                bcc     @info
                error   err_rom
        @info:
                jsr     find_bank
                bcs     @return
                getvar  V_FOUND
                beq     @return                 ; Nothing to do
                jsr     print_loading
                jsr     load_bank
                bcc     @loaded

                ; Without header the bank is never used : free it
                pha
                tya
                pha
                getvar  V_FOUND
                jsr     free_bank
                pla
                tay
                pla
                sec
        @return:
                rts

        @loaded:
                ; The ids are written at the beginning of the configuration :
                ; it is already read, each path has more than one char
                lda     mem
                sta     ptr
                clc
                lda     mem+1
                adc     #>CONF_OFF
                sta     ptr+1
                getvar  V_PENDING
                tax
                clc
                adc     #$01
                sta     (mem),y
                getvar  V_FOUND
                pha
                txa
                tay
                pla
                sta     (ptr),y
                clc
                rts
.endproc

;----------------------------------------------------------------------
; Read the first command and the signature of the file
; Output : C=1 : not a ROM
;----------------------------------------------------------------------
.proc read_info
                lda     #<HEADER
                ldy     #>HEADER
                jsr     seek_address
                lda     #HEADER_SIZE
                jsr     read_data
                cmp     #HEADER_SIZE
                bne     @wrong
                cpx     #$00
                bne     @wrong

                ldy     #HEADER_IRQ
                lda     (data),y
                cmp     #<IRQVECTOR
                bne     @wrong
                ldy     #HEADER_COUNT
                lda     (data),y
                beq     @wrong
                ; V_FILE_NAMES and V_FILE_SIGN
                ldy     #HEADER_NAMES
                lda     (data),y
                setvar  V_FILE_NAMES
                ldy     #HEADER_NAMES+1
                lda     (data),y
                setvar  V_FILE_NAMES+1
                cmp     #>BANK_START
                bcc     @wrong
                ldy     #HEADER_SIGN
                lda     (data),y
                setvar  V_FILE_SIGN
                ldy     #HEADER_SIGN+1
                lda     (data),y
                setvar  V_FILE_SIGN+1
                cmp     #>BANK_START
                bcc     @wrong

                lda     #$01                    ; It must be the end of the file
                jsr     read_data
                cmp     #$00
                beq     @strings
        @wrong:
                sec
                rts

        @strings:
                ldx     #V_FILE_NAMES
                jsr     @read_string
                ldy     #$00
        @name:
                lda     (data),y
                jsr     @store_name
                beq     @end_of_name
                iny
                cpy     #NAME_SIZE
                bne     @name
                beq     @wrong                  ; Always
        @end_of_name:
                cpy     #$00                    ; Empty name
                beq     @wrong

                ldx     #V_FILE_SIGN
                jsr     @read_string
                ldx     #$00
        @sign:
                txa
                tay
                lda     (data),y
                pha
                tya
                clc
                adc     #V_SIGN
                tay
                pla
                sta     (mem),y
                beq     @end
                inx
                cpx     #SIGN_SIZE-1
                bne     @sign
                iny
                lda     #$00                    ; Truncated
                sta     (mem),y
        @end:
                clc
                rts

        ; Read a part of the file, from the address in the variable X
        @read_string:
                ldy     #$00
                tya
        @clear:
                sta     (data),y
                iny
                cpy     #SIGN_SIZE
                bne     @clear
                txa
                tay
                lda     (mem),y
                pha
                iny
                lda     (mem),y
                tay
                pla
                jsr     seek_address
                lda     #SIGN_SIZE
                jmp     read_data

        ; Store A in V_NAME+Y. Y is kept, Z is set by A
        @store_name:
                sta     tmp
                tya
                pha
                clc
                adc     #V_NAME
                tay
                lda     tmp
                sta     (mem),y
                pla
                tay
                lda     tmp
                rts
.endproc

;----------------------------------------------------------------------
; Where must the file be loaded ?
; Output : C=0 : V_FOUND = RAM bank, 0 if there is nothing to load
;          C=1 : error, AY = message
;----------------------------------------------------------------------
.proc find_bank
                lda     #$00
                setvar  V_FOUND

                ; ROM banks : the kernel searches a command here first
                lda     #FIXED_BANK+5
        @rom:
                setvar  V_ID
                jsr     select_bank
                jsr     same_command
                jeq     @in_rom
                getvar  V_ID
                clc
                adc     #$01
                cmp     #FIXED_BANK+8
                bne     @not_fixed
                lda     #$01
        @not_fixed:
                cmp     #SET4_ID
                bne     @not_set4
                lda     #SET4_ID+3
        @not_set4:
                cmp     #LAST_ROM_ID+1
                bne     @rom

        @ram:
                setvar  V_ID
                jsr     select_bank
                jsr     same_command
                bne     @next_ram
                jsr     same_signature
                bne     @other
                getvar  V_FLAGS
                cmp     #FLAGS_FORCE
                bne     @present
        @other:
                getvar  V_FOUND
                bne     @next_ram               ; Keep the first one
                getvar  V_ID
                setvar  V_FOUND
        @next_ram:
                getvar  V_ID
                clc
                adc     #$01
                cmp     #LAST_RAM_ID+1
                bne     @ram

                getvar  V_FOUND
                bne     @check_used
                jsr     allocate_bank
                beq     @full
                setvar  V_FOUND
        @ok:
                clc
                rts

                ; This code can not replace its own bank
        @check_used:
                jsr     select_bank
                lda     TWIL_REGISTER
                eor     bank_register
                and     #RAM_BIT
                bne     @ok
                lda     TWIL_BANK
                eor     bank_set
                and     #%00000111
                bne     @ok
                lda     VIA2::PRA
                eor     bank_number
                and     #%00000111
                bne     @ok
                error   err_used
        @full:
                error   err_full

        @in_rom:
                jsr     same_signature
                beq     @same_version
                error   err_version
        @same_version:
                lda     #<str_in_rom
                ldy     #>str_in_rom
                jsr     print_verbose
                clc
                rts

        @present:
                lda     #$00
                setvar  V_FOUND
                lda     #<str_present
                ldy     #>str_present
                jsr     print_verbose
                clc
                rts
.endproc

;----------------------------------------------------------------------
; Copy the file in the bank V_FOUND. C=1 : error, AY = message
;----------------------------------------------------------------------
.proc load_bank
                getvar  V_FOUND
                jsr     select_bank

                ; The header is cleared first, and written last : if the copy
                ; stops, the bank is not valid
                ldy     #<HEADER
                lda     #$00
        @clear:
                sta     (data),y
                iny
                bne     @clear
                sta     ptr
                lda     #>HEADER
                sta     ptr+1
                ldy     #<HEADER
                jsr     bank_write

                lda     #<BANK_START
                ldy     #>BANK_START
                jsr     seek_address
                lda     #<BANK_START
                sta     ptr
                lda     #>BANK_START
                sta     ptr+1
        @page:
                lda     #$00
                jsr     read_data
                cmp     #$00
                bne     @read_error
                cpx     #$01
                bne     @read_error
                ldy     #$00
                jsr     bank_write
                inc     ptr+1
                bne     @page                   ; Until $FFFF

                jsr     same_command
                bne     @write_error
                clc
                rts

        @read_error:
                error   err_read
        @write_error:
                error   err_write
.endproc

;----------------------------------------------------------------------
; Run the first command of the banks which have just been loaded, if they
; have the autostart header
;----------------------------------------------------------------------
.proc start_banks
                lda     #$00
                setvar  V_INDEX
        @next:
                getvar  V_INDEX
                ldy     #V_PENDING
                cmp     (mem),y
                beq     @end
                tax
                clc
                adc     #$01
                setvar  V_INDEX

                lda     mem
                sta     ptr
                clc
                lda     mem+1
                adc     #>CONF_OFF
                sta     ptr+1
                txa
                tay
                lda     (ptr),y
                jsr     select_bank
                jsr     check_bank
                bne     @next
                jsr     ptr_header
                ldy     #HEADER_MAGIC
                jsr     bank_read
                cmp     #'A'
                bne     @next
                iny
                jsr     bank_read
                cmp     #'S'
                bne     @next

                ; First command in V_NAME = (cmdline)
                getvar  V_BANK_NAMES
                sta     ptr
                getvar  V_BANK_NAMES+1
                sta     ptr+1
                ldy     #$00
        @name:
                jsr     bank_read
                sta     (cmdline),y
                cmp     #$00
                beq     @run
                iny
                cpy     #NAME_SIZE
                bne     @name
                beq     @next                   ; Always
        @run:
                jsr     check_process
                bcs     @too_many
                jsr     run_command
                jcc     @next
        @error:
                lda     #$01
                setvar  V_RESULT
                jmp     @next
        @too_many:
                say     str_prefix
                lda     #V_NAME
                jsr     print_var
                say     err_process
                jmp     @error
        @end:
                rts
.endproc

;----------------------------------------------------------------------
; The kernels before 2025.2 stop the computer (KPANIC) if there are too many
; processes (4) : bkload in /etc/autoboot is already the last one
; Output : C=1 : no more process
;----------------------------------------------------------------------
.proc check_process
                ldx     #KERNEL_MAX_PROCESS
                call    XVARS
                sta     tmp
                ldx     #KERNEL_PROCESS_TABLE
                call    XVARS
                sta     ptr
                sty     ptr+1
                ldy     #$00
        @next:
                lda     (ptr),y
                beq     @free
                iny
                cpy     tmp
                bne     @next
                sec
                rts
        @free:
                clc
                rts
.endproc
