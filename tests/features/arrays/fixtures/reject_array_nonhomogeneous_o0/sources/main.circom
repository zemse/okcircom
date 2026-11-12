pragma circom 2.2.3;

// Inline array elements of different dimensions (T2017).
template RejectArrayNonhomogeneous() {
    signal input a;
    signal output o;
    var v[2] = [1, [2, 3]];
    o <== a * v[0];
}

component main = RejectArrayNonhomogeneous();
