pragma circom 2.0.0;
template A() {
    signal input a;
    compute { a <-- 1; }
}
component main = A();
