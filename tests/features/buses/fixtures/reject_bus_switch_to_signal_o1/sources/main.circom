pragma circom 2.2.3;

// An inline switch of buses assigned to a plain signal (T2059).
bus B() {
    signal x;
}

template T(c) {
    B input a;
    B input b;
    signal output o;
    o <== c ? a : b;
}

component main = T(1);
