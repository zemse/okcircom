pragma circom 2.2.3;

template RejectDimensionMismatch() {
    signal input a[2];
    signal output o[3];
    o <== a;
}

component main = RejectDimensionMismatch();
