pragma circom 2.2.3;

template LinearConstant() {
    signal input a;
    signal fixed;
    signal output out;
    fixed <== 7;
    out <== 3 * a + fixed - 2;
}

component main = LinearConstant();
