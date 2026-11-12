pragma circom 2.2.3;

include "inner.circom";

template Outer(k) {
    signal input in;
    signal output out;
    component first = Inner(k);
    component second = Inner(k + 1);
    first.in <== in;
    second.in <== first.out;
    out <== second.out * in;
}
