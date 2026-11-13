pragma circom 2.2.3;

// Inputs and intermediates nothing constrains.
template Unused() {
    signal input a;
    signal input b;
    signal t;
    signal output o;
    t <-- a;
    o <== a * a;
}

component main = Unused();
