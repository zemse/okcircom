pragma circom 2.2.3;

template RejectNonquadratic() {
    signal input a;
    signal input b;
    signal input c;
    signal output o;
    o <== a * b * c;
}

component main = RejectNonquadratic();
