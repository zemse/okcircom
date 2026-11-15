pragma circom 2.0.0;
template A() {
    signal input a;
    log("a // b");
}
component main = A();
