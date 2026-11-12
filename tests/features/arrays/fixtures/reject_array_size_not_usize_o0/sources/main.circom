pragma circom 2.2.3;

// An array length that is not a host integer: -1 is p - 1 in the field.
template RejectArraySizeNotUsize() {
    signal input a;
    signal output o;
    signal x[-1];
    o <== a;
}

component main = RejectArraySizeNotUsize();
