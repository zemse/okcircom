pragma circom 2.2.3;

template RejectUnknownBranch() {
    signal input a;
    signal output o;
    if (a == 0) {
        o <== 1;
    } else {
        o <== 2;
    }
}

component main = RejectUnknownBranch();
