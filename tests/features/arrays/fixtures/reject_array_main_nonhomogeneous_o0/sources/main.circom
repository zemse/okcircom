pragma circom 2.2.3;

// A main-component inline-array argument with elements of different dimensions (T2017).
template RejectArrayMainNonhomogeneous(v) {
    signal input x;
    signal output y;
    y <== x * v[0];
}

component main = RejectArrayMainNonhomogeneous([1, [2]]);
