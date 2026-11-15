pragma circom 2.2.3;
pragma custom_templates;
include "lib.circom";

template Main() {
    signal input a;
    signal output o;
    component g = G();
    g.a <== a;
    o <== g.o;
}

component main = Main();
