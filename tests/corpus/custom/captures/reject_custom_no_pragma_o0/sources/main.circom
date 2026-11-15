pragma circom 2.2.3;

// CG04: the file declaring a custom template lacks the pragma.
template custom G() {
    signal input a;
    signal output o;
    o <-- a;
}

template custom K() {
    signal input a;
    signal output o;
    o <-- a;
}

component main = G();
