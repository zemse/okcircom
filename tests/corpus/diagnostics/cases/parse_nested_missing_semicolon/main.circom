pragma circom 2.0.0;
template A() {
    signal input a;
    var x = 0;
    if (a == 0) {
        x = 1
    } else {
        x = 2
    }
}
component main = A();
