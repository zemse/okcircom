pragma circom 2.2.3;

// One library reached through an include directory and through a relative path is loaded once.
include "square.circom";
include "../lib/square.circom";

template T() {
    signal input a;
    signal output o;
    component s = Square();
    s.x <== a;
    o <== s.y;
}

component main = T();
