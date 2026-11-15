pragma circom 2.2.3;
pragma custom_templates;

// Inputs fed constants and other custom outputs.
template custom Add() {
    signal input a;
    signal input b;
    signal output c;
    c <-- a + b;
}

template Main() {
    signal input x;
    signal output o;
    component p = Add();
    component q = Add();
    p.a <== 1;
    p.b <== 2;
    q.a <== p.c;
    q.b <== x;
    o <== q.c;
}

component main = Main();
