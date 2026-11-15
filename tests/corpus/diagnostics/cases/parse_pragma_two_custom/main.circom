pragma circom 2.0.0;
pragma custom_templates;
pragma custom_templates;
template A() {
    signal input a;
    signal output b;
    b <== a;
}
component main = A();
