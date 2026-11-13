pragma circom 2.0.0;

include "circuits/gates.circom";

template Gates() {
    signal input a;
    signal input b;
    signal output out[6];
    component x = XOR();
    component y = AND();
    component z = OR();
    component n = NOT();
    component na = NAND();
    component no = NOR();
    x.a <== a; x.b <== b; out[0] <== x.out;
    y.a <== a; y.b <== b; out[1] <== y.out;
    z.a <== a; z.b <== b; out[2] <== z.out;
    n.in <== a; out[3] <== n.out;
    na.a <== a; na.b <== b; out[4] <== na.out;
    no.a <== a; no.b <== b; out[5] <== no.out;
}

component main = Gates();
