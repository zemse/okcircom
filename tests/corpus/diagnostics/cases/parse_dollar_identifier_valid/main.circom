pragma circom 2.0.0;
template A() {
    signal input $a;
    signal output _b$;
    _b$ <== $a;
}
component main = A();
