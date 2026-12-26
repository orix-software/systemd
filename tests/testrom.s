; Test ROM for banks.s. Its first command creates /t/v<VERSION>b<ID>_<n>, n = number of times it
; was started since the ROM was loaded : the counter is in the bank, so it only changes in RAM.
; REBUILT=1 : same signature, but it creates /t/r<VERSION>b<ID>_<n>
;   ca65 -ttelestrat -D AUTOSTART=1 -D VERSION=1 -D REBUILT=0 -D ID=49 testrom.s      command bt1
.include "telestrat.inc"
.include "fcntl.inc"
.segment "CODE"
start:
    lda     #<32
    ldy     #>32
    .byte   $00, XMALLOC
    sta     VARLNG
    sty     VARLNG+1
    inc     counter
    ldy     #$00
@copy:
    lda     path,y
    sta     (VARLNG),y
    beq     @end
    iny
    bne     @copy
@end:
    lda     VARLNG
    ldy     VARLNG+1
    .byte   $00, XWSTR0
    lda     #<crlf
    ldy     #>crlf
    .byte   $00, XWSTR0
    lda     VARLNG
    ldx     VARLNG+1
    ldy     #O_CREAT|O_WRONLY
    .byte   $00, XOPEN
    ldy     #$00
    .byte   $00, XCLOSE
    lda     #$00
    rts
crlf:       .byte   $0D, $0A, 0
path:       .byte   "/t/"
.if REBUILT
            .byte   "r"
.else
            .byte   "v"
.endif
            .byte   '0'+VERSION, "b", ID, "_"
counter:    .byte   "0", 0
name:       .byte   "bt", ID, 0
address:    .addr   start
signature:  .byte   "Test ", ID, " version ", '0'+VERSION, 0
.segment "ORIXVECT"
    .byte   $01
.if AUTOSTART
    .byte   "AS"
.else
    .byte   0, 0
.endif
    .addr   address, name
    .byte   $01
    .addr   signature
.segment "CPUVECT"
    .addr   start, start, IRQVECTOR
