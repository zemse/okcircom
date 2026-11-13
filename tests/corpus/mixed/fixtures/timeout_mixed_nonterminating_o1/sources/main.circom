pragma circom 2.2.3;

// A known loop that never ends: the reference runs until the capture limit kills it; okcircom stops at
// the functions lane's iteration bound.
template T() {
    signal input a;
    signal output o;
    var i = 0;
    while (i >= 0) {
        i++;
    }
    o <== a * i;
}

component main = T();
