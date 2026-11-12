pragma circom 2.2.3;

template ConstantsFolding() {
    signal input x;
    signal output o[5];
    signal k1;
    signal k2;
    signal k3;
    signal unused_const;
    k1 <== 5;
    k2 <== k1 * 3;
    k3 <== k2 + k1;
    unused_const <== 99;
    var folded = 2 * 3 + 4;
    o[0] <== k3 * x;
    o[1] <== k1 * k2;
    o[2] <== folded * x + folded;
    o[3] <== (x + k1) * (x - k1);
    o[4] <== k1;
}

component main = ConstantsFolding();
