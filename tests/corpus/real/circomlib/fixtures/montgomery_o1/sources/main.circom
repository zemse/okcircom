pragma circom 2.0.0;

include "circuits/montgomery.circom";

template Roundtrip() {
    signal input in[2];
    signal output out[2];
    component e2m = Edwards2Montgomery();
    component dbl = MontgomeryDouble();
    component sum = MontgomeryAdd();
    component m2e = Montgomery2Edwards();
    e2m.in <== in;
    dbl.in <== e2m.out;
    sum.in1 <== dbl.out;
    sum.in2 <== e2m.out;
    m2e.in <== sum.out;
    out <== m2e.out;
}

component main = Roundtrip();
