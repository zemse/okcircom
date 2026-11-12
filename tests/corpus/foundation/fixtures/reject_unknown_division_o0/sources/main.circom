pragma circom 2.2.3;

template RejectUnknownDivision() {
    signal input a;
    signal input b;
    signal output o;
    o <== a \ b;
}

component main = RejectUnknownDivision();
